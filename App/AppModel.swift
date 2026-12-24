import Foundation
import LunaMotionCore
import SwiftUI
import UIKit

/// 把"姿态 → 控制律 → TCP 指令"串起来的那一层。
/// 30 Hz 出指令，10 Hz 读角度，全部在串行主线程定时器上跑，够用也够好查。
@MainActor
final class AppModel: ObservableObject {
    struct Telemetry {
        var poseYaw: Double?
        var posePitch: Double?
        var poseRate: Double = 0
        var cameraYaw: Double?
        var cameraPitch: Double?
        var stick = GimbalCommand.stopped
        var sentStick = GimbalCommand.stopped
        var sentAngle: (yaw: Double, pitch: Double)?
        var isHolding = false
    }

    @Published private(set) var linkState: LunaLink.State = .idle
    @Published private(set) var telemetry = Telemetry()
    @Published private(set) var logLines: [String] = []
    @Published private(set) var isTracking = false
    @Published private(set) var isAuthorized: Bool?
    /// 相机回报的录制状态。按钮显示的是"相机实际在做什么"，不是"我刚点了什么"。
    @Published private(set) var capture = CaptureStatus.idle
    /// 起停命令刚发出去、还没收到状态回报的这 1 s 内，按钮先禁用，避免连点打架。
    @Published private(set) var isCapturePending = false

    // MARK: 监视器

    /// 图传画面统计（分辨率、帧数、码率…），来自解码管线。
    @Published private(set) var live = LiveMonitor.Snapshot()
    @Published private(set) var liveFPS: Double = 0
    /// 用户/自动打开了图传（相机端编码器开着）。
    @Published private(set) var isLiveOn = false
    @Published private(set) var liveFallbackTried = false
    /// 已经自动重试过几次开流。
    @Published private(set) var liveAttempt = 0
    /// 画面渲染层，交给 SwiftUI 的预览视图挂载。
    let previewSurface = PreviewSurface()

    var mode: ControlMode = .velocity { didSet { applyConfiguration() } }
    @Published var captureMode: LunaCaptureMode = .normal
    @Published var panDegPerSecondPerUnit: Double = 0.72 { didSet { applyConfiguration() } }
    @Published var tiltDegPerSecondPerUnit: Double = 0.60 { didSet { applyConfiguration() } }
    @Published var deadbandDeg: Double = 0.6 { didSet { applyConfiguration() } }
    @Published var invertPan = false { didSet { applyConfiguration() } }
    @Published var invertTilt = false { didSet { applyConfiguration() } }

    private let link = LunaLink()
    private let motion = MotionSource()
    private let monitor = LiveMonitor()
    private let liveStatsFormatter = ByteCountFormatter()
    private var liveWatchdog: DispatchWorkItem?
    private var controller = GimbalController()
    private var mapper = AttitudeMapper()
    private var kinematics = PoseKinematics()

    private var cameraAngle: GimbalReadback?
    private var cameraAngleTimestamp: TimeInterval = 0
    private var tickTimer: Timer?
    private var pollTimer: Timer?
    private var statusTimer: Timer?
    private var pendingReleaseWork: DispatchWorkItem?
    private var lastTickTimestamp: TimeInterval = 0
    private var lastSentStick: GimbalCommand?
    private var lastSentAngle: (yaw: Double, pitch: Double)?

    init() {
        wireLink()
        wireMotion()
        wireMonitor()
        applyConfiguration()
    }

    var canTrack: Bool { linkState == .ready && motion.isAvailable }

    /// 和 Info.plist 里的版本号保持一致，界面上直接显示，用来确认手机上装的是不是这一版。
    static let buildTag = "0.2 (5)"

    var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    // MARK: - 连接

    func connect() {
        appendLog("开始连接相机")
        link.start()
    }

    func disconnect() {
        stopTracking()
        link.close()
    }

    // MARK: - 体感

    func toggleTracking() {
        if isTracking {
            stopTracking()
        } else {
            startTracking()
        }
    }

    func startTracking() {
        guard linkState.isReady else {
            appendLog("链路还没就绪，先连上相机 Wi-Fi 再开体感")
            return
        }
        guard motion.isAvailable else {
            appendLog("这台设备没有可用的 device motion")
            return
        }
        controller.reset()
        kinematics.reset()
        lastSentStick = nil
        lastSentAngle = nil
        lastTickTimestamp = 0
        motion.start()
        startTimers()
        isTracking = true
        appendLog("体感已开启（\(mode.title)）")
    }

    func stopTracking() {
        guard isTracking else { return }
        isTracking = false
        stopTimers()
        motion.stop()
        controller.stop()
        link.release()
        lastSentStick = nil
        lastSentAngle = nil
        appendLog("体感已停止，已发停止指令")
    }

    /// 把"当前手机朝向"记成零位。
    func calibrate() {
        if let quaternion = motion.latestQuaternion {
            mapper.calibrate(quaternion)
            appendLog("已校准零位")
        } else {
            appendLog("还没收到姿态数据，等体感跑起来再校准")
        }
        controller.reset()
        lastSentAngle = nil
    }

    func recenterGimbal() {
        link.recenter()
        controller.reset()
        lastSentAngle = nil
        appendLog("云台回中")
    }

    // MARK: - 录制

    var canRecord: Bool { linkState == .ready && !isCapturePending }

    /// 一个按钮两件事：相机没在录就发 cmd 4，在录就发 cmd 5。
    /// 判断依据是相机回报的 `capture.isRecording`，不是本地记的开关——手机上按相机机身键
    /// 起停时，本地开关会立刻和真相对不上。
    func toggleRecording() {
        guard linkState.isReady else {
            appendLog("链路还没就绪，先连上相机再录")
            return
        }
        let shouldStart = !capture.isRecording
        if shouldStart {
            link.startRecording(mode: captureMode)
        } else {
            link.stopRecording(mode: captureMode)
        }
        markCapturePending()
    }

    /// 相机机身键起停时，App 这边不该再拦一次。直接问一次状态即可。
    func refreshCaptureStatus() {
        guard linkState.isReady else { return }
        link.requestCaptureStatus()
    }

    private func markCapturePending() {
        isCapturePending = true
        pendingReleaseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.isCapturePending = false }
        }
        pendingReleaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    // MARK: - 监视器

    var canMonitor: Bool { linkState.isReady }

    /// 监视器开关。打开会先让相机切到拍摄视图，再开图传编码器。
    func toggleMonitor() {
        if isLiveOn {
            stopMonitor(notifyCamera: true)
        } else {
            startMonitor()
        }
    }

    /// `attempt`：0 = 主用参数，1 = 备用参数，2 以上交替。相机偶尔会把第一次 `cmd 1` 吞掉，
    /// 所以没画面就按 4 s 节奏重开，最多 4 次，每次换一套参数。
    func startMonitor(attempt: Int = 0) {
        guard linkState.isReady else {
            appendLog("链路还没就绪，先连上相机再看画面")
            return
        }
        liveAttempt = attempt
        liveFallbackTried = attempt > 0
        isLiveOn = true
        monitor.reset()
        previewSurface.flush()
        let fallback = attempt % 2 == 1
        appendLog("打开监视器（第 \(attempt + 1) 次，\(fallback ? "备用" : "主用")编码参数）")
        link.openLiveStream(fallback: fallback)
        scheduleLiveWatchdog()
    }

    /// `notifyCamera = false` 用于链路已断（相机那头不用再发 cmd 2）。
    func stopMonitor(notifyCamera: Bool = true) {
        guard isLiveOn || link.videoBytes > 0 else { return }
        liveWatchdog?.cancel()
        liveWatchdog = nil
        isLiveOn = false
        if notifyCamera, linkState.isReady { link.stopLiveStream() }
        monitor.reset()
        previewSurface.flush()
        live = LiveMonitor.Snapshot()
        liveFPS = 0
        appendLog("监视器已关闭")
    }

    /// 开了图传但 4 s 没画面：换参数重开，最多 4 次。4 次都没画面就把现状写进日志，
    /// 用户导出日志后能直接看出卡在哪一步（没收到包 / 没参数集 / 解码失败）。
    private func scheduleLiveWatchdog() {
        liveWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.isLiveOn, self.live.frames == 0 else { return }
                if self.liveAttempt < 3 {
                    let next = self.liveAttempt + 1
                    self.appendLog("4 秒没画面，第 \(next + 1) 次重开图传")
                    self.startMonitor(attempt: next)
                    return
                }
                self.appendLog("图传开了 4 次都没画面，停在：\(self.live.statusText)")
                self.appendLog("诊断：包 \(self.live.packets)、字节 \(self.link.videoBytes)、"
                    + "子流 \(self.substreamText)、坏帧 \(self.link.reassemblerProblems.badChecksums)")
                self.appendLog("把日志导出来发我，一眼能定位是相机没推流还是解码没成")
            }
        }
        liveWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    private func wireMonitor() {
        // 图传片段到达时链路队列直接在跑，这里只把字节丢进解码管线，不做格式化
        let monitor = self.monitor
        let surface = self.previewSurface
        link.onVideoChunk = { chunk in
            monitor.ingest(chunk)
            // 前 1 MB 码流落盘：万一参数集/封装和预期不一样，有这个文件能离线看
            LunaLog.shared.capture(chunk)
        }
        link.onRawMedia = { substream, payload in
            guard substream != LunaMedia.videoSubstream else { return }
            LunaLog.shared.log("媒体子流 0x\(String(format: "%02X", substream)) 载荷 \(UCD2.hex(payload, limit: 24))", tag: "media")
        }

        monitor.onLog = { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
        monitor.onSnapshot = { [weak self] snapshot in
            Task { @MainActor in self?.applyLiveSnapshot(snapshot) }
        }
        monitor.onFrame = { pixel in
            surface.display(pixel)
        }
        link.onLiveStreamRejected = { [weak self] in
            Task { @MainActor in
                guard let self, self.isLiveOn, self.liveAttempt < 3 else { return }
                self.appendLog("相机拒绝了这套编码参数，换另一套重试")
                self.startMonitor(attempt: self.liveAttempt + 1)
            }
        }
    }

    private func applyLiveSnapshot(_ snapshot: LiveMonitor.Snapshot) {
        live = snapshot
        liveFPS = snapshot.fps
        if snapshot.frames == 1 {
            appendLog("图传第一帧：\(snapshot.codec?.title ?? "?") \(snapshot.width)×\(snapshot.height)")
        }
    }

    var liveSummaryText: String {
        guard isLiveOn else { return "监视器关闭" }
        return live.statusText
    }

    var liveBytesText: String {
        liveStatsFormatter.string(fromByteCount: Int64(live.bytes))
    }

    /// 相机推了哪些子流。只推了非 0x20 的子流 = 视频流的开关没打开。
    var substreamText: String {
        guard !link.substreamCounts.isEmpty else { return "无" }
        return link.substreamCounts
            .sorted { $0.key < $1.key }
            .map { String(format: "0x%02X×%d", $0.key, $0.value) }
            .joined(separator: " ")
    }

    /// 界面和「复制诊断」共用的一份现状。
    var liveDiagnostics: [String] {
        [
            "链路：\(linkState)",
            "监视器：\(isLiveOn ? "开" : "关")（第 \(liveAttempt + 1) 次尝试）",
            "状态：\(live.statusText)",
            "媒体包：\(live.packets) 个 / \(liveBytesText)",
            "子流：\(substreamText)",
            "编码：\(live.codec?.title ?? "未判定")，参数集 \(live.parameterSetCount) 个，分辨率 \(live.resolutionText)",
            "解出帧数：\(live.frames)（关键帧 \(live.keyFrames)）",
            "分帧坏帧：\(link.reassemblerProblems.badChecksums)",
        ]
    }

    var diagnosticsText: String {
        liveDiagnostics.joined(separator: "\n")
    }

    var logFileURL: URL { LunaLog.shared.logURL }

    // MARK: - 定时循环

    private func startTimers() {
        stopTimers()
        let tick = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        let poll = Timer(timeInterval: 1.0 / 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isTracking, self.linkState.isReady else { return }
                self.link.requestAngle()
            }
        }
        RunLoop.main.add(tick, forMode: .common)
        RunLoop.main.add(poll, forMode: .common)
        tickTimer = tick
        pollTimer = poll
    }

    private func stopTimers() {
        tickTimer?.invalidate()
        pollTimer?.invalidate()
        tickTimer = nil
        pollTimer = nil
    }

    private func tick() {
        guard isTracking, linkState.isReady else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = lastTickTimestamp == 0
            ? 1.0 / 30.0
            : min(0.1, max(1.0 / 240.0, now - lastTickTimestamp))
        lastTickTimestamp = now

        let pose = kinematics.sample(now: now, maxAge: 0.25)
        let rates = kinematics.rates(at: now)
        let input = GimbalController.Input(
            pose: pose,
            rates: rates,
            poseAge: pose.map { now - $0.timestamp } ?? .infinity,
            cameraYaw: cameraAngle?.yaw,
            cameraPitch: cameraAngle?.pitch,
            cameraAngleAge: cameraAngle == nil ? .infinity : now - cameraAngleTimestamp,
            dt: dt
        )

        switch controller.step(input) {
        case .stick(let command):
            if command != lastSentStick {
                link.sendMove(horizontal: command.horizontal, vertical: command.vertical)
                lastSentStick = command
                telemetry.sentStick = command
            }
        case .angle(let yaw, let pitch):
            link.sendAngle(yaw: yaw, pitch: pitch)
            lastSentAngle = (yaw, pitch)
            telemetry.sentAngle = (yaw, pitch)
        case .idle:
            break
        }

        telemetry.poseYaw = pose?.yawDeg
        telemetry.posePitch = pose?.pitchDeg
        telemetry.poseRate = rates.yawDegPerSecond
        telemetry.stick = controller.lastStick
        telemetry.isHolding = controller.isHolding
    }

    // MARK: - 装配

    private func wireLink() {
        // 链路回调在串行队列上触发，这里显式跳回主 actor，避免跨线程改 @Published。
        link.onState = { [weak self] state in
            Task { @MainActor in self?.handleLinkState(state) }
        }
        link.onAngle = { [weak self] readback in
            Task { @MainActor in self?.handleAngle(readback) }
        }
        link.onCaptureStatus = { [weak self] status in
            Task { @MainActor in self?.handleCaptureStatus(status) }
        }
        link.onLog = { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
    }

    private func handleLinkState(_ state: LunaLink.State) {
        linkState = state
        appendLog("链路状态：\(state)")
        if state.isReady {
            startStatusTimer()
            // 连上就把监视器打开：这是台监视器，不打开等于黑屏
            if !isLiveOn { startMonitor() }
        } else {
            stopStatusTimer()
            capture = .idle
            liveWatchdog?.cancel()
            liveWatchdog = nil
            if isLiveOn || link.videoBytes > 0 {
                stopMonitor(notifyCamera: false)
            }
        }
        if !state.isReady { stopTracking() }
    }

    private func handleCaptureStatus(_ status: CaptureStatus) {
        let changed = status != capture
        capture = status
        if changed {
            if let elapsed = status.elapsedText {
                appendLog("拍摄状态：\(status.title)  \(elapsed)")
            } else {
                appendLog("拍摄状态：\(status.title)")
            }
        }
    }

    /// 1 Hz 问一次拍摄状态：比等 8208 通知稳，又不至于像 5 Hz 那样在相机写文件时堆请求。
    private func startStatusTimer() {
        stopStatusTimer()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.linkState.isReady else { return }
                self.link.requestCaptureStatus()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        statusTimer = timer
        link.requestCaptureStatus()
    }

    private func stopStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = nil
    }

    private func handleAngle(_ readback: GimbalReadback) {
        cameraAngle = readback
        cameraAngleTimestamp = ProcessInfo.processInfo.systemUptime
        telemetry.cameraYaw = readback.yaw
        telemetry.cameraPitch = readback.pitch
    }

    private func wireMotion() {
        motion.onAttitude = { [weak self] quaternion, timestamp in
            guard let self else { return }
            let mapped = self.mapper.mapped(quaternion)
            self.kinematics.push(
                PoseSample(timestamp: timestamp, yawDeg: mapped.yaw, pitchDeg: mapped.pitch)
            )
        }
    }

    private func applyConfiguration() {
        var configuration = ControllerConfiguration()
        configuration.mode = mode
        configuration.panDegPerSecondPerUnit = panDegPerSecondPerUnit
        configuration.tiltDegPerSecondPerUnit = tiltDegPerSecondPerUnit
        configuration.deadbandDeg = deadbandDeg
        configuration.invertPan = invertPan
        configuration.invertTilt = invertTilt
        controller.configuration = configuration
        mapper.invertYaw = invertPan
        mapper.invertPitch = invertTilt
    }

    private func appendLog(_ line: String) {
        // 一份给界面，一份落盘（带毫秒时间戳），导出后可直接看出时序
        LunaLog.shared.log(line, tag: "app")
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logLines.append("\(stamp)  \(line)")
        if logLines.count > 400 { logLines.removeFirst(logLines.count - 400) }
    }

    /// 把现状 + 最近日志复制到剪贴板，方便直接粘给我。
    func copyDiagnostics() {
        let text = (liveDiagnostics + ["", "—— 最近日志 ——"] + logLines.suffix(80))
            .joined(separator: "\n")
        UIPasteboard.general.string = text
        appendLog("诊断信息已复制到剪贴板")
    }

    func clearLog() {
        logLines.removeAll()
        LunaLog.shared.clear()
        appendLog("日志已清空")
    }
}
