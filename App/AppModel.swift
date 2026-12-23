import Foundation
import LunaMotionCore
import SwiftUI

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

    @Published var mode: ControlMode = .velocity { didSet { applyConfiguration() } }
    @Published var panDegPerSecondPerUnit: Double = 0.72 { didSet { applyConfiguration() } }
    @Published var tiltDegPerSecondPerUnit: Double = 0.60 { didSet { applyConfiguration() } }
    @Published var deadbandDeg: Double = 0.6 { didSet { applyConfiguration() } }
    @Published var invertPan = false { didSet { applyConfiguration() } }
    @Published var invertTilt = false { didSet { applyConfiguration() } }

    private let link = LunaLink()
    private let motion = MotionSource()
    private var controller = GimbalController()
    private var mapper = AttitudeMapper()
    private var kinematics = PoseKinematics()

    private var cameraAngle: GimbalReadback?
    private var cameraAngleTimestamp: TimeInterval = 0
    private var tickTimer: Timer?
    private var pollTimer: Timer?
    private var lastTickTimestamp: TimeInterval = 0
    private var lastSentStick: GimbalCommand?
    private var lastSentAngle: (yaw: Double, pitch: Double)?

    init() {
        wireLink()
        wireMotion()
        applyConfiguration()
    }

    var canTrack: Bool { linkState == .ready && motion.isAvailable }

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
        link.onLog = { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
    }

    private func handleLinkState(_ state: LunaLink.State) {
        linkState = state
        appendLog("链路状态：\(state)")
        if !state.isReady { stopTracking() }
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
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logLines.append("\(stamp)  \(line)")
        if logLines.count > 200 { logLines.removeFirst(logLines.count - 200) }
    }
}
