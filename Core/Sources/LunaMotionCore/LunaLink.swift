import Foundation
import Network

/// Luna Ultra 的 TCP 控制链路（`192.168.42.1:6666`）。
///
/// 建链顺序（社区实机验证）：
/// 1. 手机先加入相机 AP（这步在系统设置里，App 不代劳）；
/// 2. 连 TCP，发 17 字节 preface；
/// 3. 等相机回 type-5 greeting；
/// 4. 每 2 s 发一个空 type-5 心跳；
/// 5. cmd 8 读设备信息 → cmd 39 查授权 → cmd 15 读拍摄状态 → cmd 118 `{1:5}` 唤醒云台。
///
/// BLE 那一层（BE80/BE81/BE82 + scheme-3 密钥交换 + 机主在相机上确认）只负责
/// "证明手机被授权 + 读出相机 Wi-Fi 密码"，本原型不实现：先用官方 App 连一次，
/// 后续如果 cmd 39 返回未授权，再考虑接 BLE 配对。
public final class LunaLink: @unchecked Sendable {
    public enum State: Equatable {
        case idle
        case connecting
        case handshaking
        case ready
        case failed(String)
        case closed

        public var isReady: Bool { self == .ready }
    }

    public struct Configuration: Sendable {
        public var host: String = "192.168.42.1"
        public var port: UInt16 = 6666
        public var heartbeatInterval: TimeInterval = 2.0
        public var connectTimeout: TimeInterval = 8.0

        public init() {}
    }

    public var onState: ((State) -> Void)?
    public var onAngle: ((GimbalReadback) -> Void)?
    public var onCaptureStatus: ((CaptureStatus) -> Void)?
    /// 图传码流片段（已剥掉 9 字节内层头），在链路队列上回调，不要在里头做重活。
    public var onVideoChunk: (([UInt8]) -> Void)?
    /// 原始媒体载荷（含 9 字节内层头），诊断用：首次出现非视频子流时上层可以落盘看看结构。
    public var onRawMedia: ((UInt8, [UInt8]) -> Void)?
    /// `cmd 1` 被拒（多半是编码参数那套固件不吃），上层可以换备用参数重试。
    public var onLiveStreamRejected: (() -> Void)?
    public var onLog: ((String) -> Void)?

    public private(set) var state: State = .idle

    private let configuration: Configuration
    private let queue = DispatchQueue(label: "luna.link")
    private var connection: NWConnection?
    private var reassembler = UCD2Reassembler()
    private var sequence: UInt8 = 0
    private var requestID: UInt32 = 1
    private var pending: [UInt32: PendingCommand] = [:]
    private var heartbeatTimer: DispatchSourceTimer?
    private var timeoutWorkItem: DispatchWorkItem?
    private var didHandshake = false
    private var lastAngle: GimbalReadback?
    private var closeRequested = false
    private var lastUnknownSubstream: UInt8?
    /// 收到过多少字节图传，用来判断"开了但没画面"。
    public private(set) var videoBytes: Int = 0
    /// 媒体帧（type=1）个数，含非视频子流。
    public private(set) var mediaFrames: Int = 0
    /// 视频子流（0x20）帧数。
    public private(set) var videoFrames: Int = 0
    /// 各子流出现次数，诊断"相机到底推了什么"。
    public private(set) var substreamCounts: [UInt8: Int] = [:]
    /// 最后一个媒体帧的载荷长度。
    public private(set) var lastMediaSize: Int = 0
    /// 分帧器的坏帧计数（校验和/头部不合法）。
    public var reassemblerProblems: (badChecksums: Int, rejectedHeaders: Int) {
        (reassembler.badChecksums, reassembler.rejectedHeaders)
    }

    private enum PendingCommand {
        case getAngle
        case setAngle
        case move
        case authorization
        case captureStatus
        case captureAction
        case liveStream
        case other
    }

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    // MARK: - 公开接口

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.connection == nil else { return }
            self.closeRequested = false
            self.didHandshake = false
            self.reassembler.reset()
            self.sequence = 0
            self.requestID = 1
            self.pending.removeAll()
            self.mediaFrames = 0
            self.videoFrames = 0
            self.videoBytes = 0
            self.substreamCounts.removeAll()
            self.lastMediaSize = 0
            self.lastUnknownSubstream = nil
            self.setState(.connecting)
            self.log("连接 \(self.configuration.host):\(self.configuration.port)")

            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 8
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.allowLocalEndpointReuse = true
            // 相机 Wi-Fi 没有外网，别让系统把连接挑到蜂窝上去
            parameters.prohibitedInterfaceTypes = [.cellular]
            let endpoint = NWEndpoint.Host(self.configuration.host)
            let port = NWEndpoint.Port(rawValue: self.configuration.port) ?? 6666
            let connection = NWConnection(host: endpoint, port: port, using: parameters)
            self.connection = connection
            self.startTimeout()
            self.attach(connection)
            connection.start(queue: self.queue)
        }
    }

    public func close() {
        queue.async { [weak self] in
            guard let self else { return }
            self.closeRequested = true
            self.releaseOnClose()
            self.teardown(reason: "主动断开")
        }
    }

    public func sendMove(horizontal: Int, vertical: Int) {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.send(code: LunaCommand.gimbalControl,
                      body: LunaGimbalBody.move(horizontal: horizontal, vertical: vertical),
                      kind: .move)
        }
    }

    /// 读一次角度。建议由外部 10 Hz 定时器调用，别和 30 Hz 指令叠在一起刷。
    public func requestAngle() {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.send(code: LunaCommand.gimbalControl, body: LunaGimbalBody.getAngle, kind: .getAngle)
        }
    }

    public func sendAngle(yaw: Double, pitch: Double) {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.send(code: LunaCommand.gimbalControl,
                      body: LunaGimbalBody.setAngle(roll: 0, pitch: pitch, yaw: yaw),
                      kind: .setAngle)
        }
    }

    public func recenter() {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.send(code: LunaCommand.gimbalControl, body: LunaGimbalBody.backCenter, kind: .other)
        }
    }

    // MARK: - 录制

    /// cmd 4 开始录制，正文 `08 01`。相机在拍照模式下会变成拍一张，看 `onCaptureStatus` 回报的实际状态。
    public func startRecording(mode: LunaCaptureMode = .normal) {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.log("开始录制（cmd 4, mode \(mode.rawValue)）")
            self.send(code: LunaCommand.startCapture, body: LunaCaptureBody.start(mode: mode), kind: .captureAction)
        }
    }

    /// cmd 5 停止录制，正文 `10 01`（模式在 field 2）。
    public func stopRecording(mode: LunaCaptureMode = .normal) {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.log("停止录制（cmd 5, mode \(mode.rawValue)）")
            self.send(code: LunaCommand.stopCapture, body: LunaCaptureBody.stop(mode: mode), kind: .captureAction)
        }
    }

    /// 读一次拍摄状态。录制中建议 1 Hz 由外部定时器调用，别更密：
    /// 相机在写文件时被频繁追问会堆请求。
    public func requestCaptureStatus() {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.send(code: LunaCommand.getCaptureStatus, body: [], kind: .captureStatus)
        }
    }

    /// 松手时调用：停发两次，间隔 150 ms。实测只发一次偶尔会漏（尤其在别的任务里取消时）。
    public func release() {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.send(code: LunaCommand.gimbalControl,
                      body: LunaGimbalBody.move(horizontal: 0, vertical: 0),
                      kind: .move)
            self.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.state.isReady else { return }
                self.send(code: LunaCommand.gimbalControl,
                          body: LunaGimbalBody.move(horizontal: 0, vertical: 0),
                          kind: .move)
            }
        }
    }

    // MARK: - 图传（监视器）

    /// 打开图传，顺序按社区实机实现：
    ///
    /// `cmd 8`（拍摄视图那组选项）→ `cmd 15`（读拍摄状态）→ **等 2 s** → `cmd 118 {1:5}`（切拍摄视图）
    /// → `cmd 1`（开编码器，正文是编码参数）。
    ///
    /// 那 2 秒不是客气话：相机要真正切进拍摄视图并拉起预览管线，早发 `cmd 1` 会被丢掉或回 500，
    /// 表现就是"命令说受理了，但一个媒体包都不来"。`fallback = true` 用另一套编码参数。
    public func openLiveStream(fallback: Bool = false) {
        queue.async { [weak self] in
            guard let self, self.state.isReady else {
                self?.log("链路还没就绪，开不了图传")
                return
            }
            self.log("打开图传：cmd 8 → cmd 15 → 等 2 s → cmd 118 → cmd 1\(fallback ? "（备用参数）" : "")")
            self.send(code: LunaCommand.getOptions, body: LunaOptionsBody.captureView, kind: .other)
            self.send(code: LunaCommand.getCaptureStatus, body: [], kind: .captureStatus)

            self.queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.state.isReady else { return }
                self.send(code: LunaCommand.setAccessCameraFileState, body: LunaBody.wakeGimbal, kind: .other)
                self.queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, self.state.isReady else { return }
                    self.send(code: LunaCommand.startLiveStream,
                              body: fallback ? LunaLiveBody.startFallback : LunaLiveBody.startPrimary,
                              kind: .liveStream)
                }
            }
        }
    }

    /// 兼容旧调用点。
    public func startLiveStream(fallback: Bool = false) {
        openLiveStream(fallback: fallback)
    }

    /// 关图传：cmd 2 空正文。相机不停编码就会一直发热、吃电量。
    public func stopLiveStream() {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.log("关闭图传")
            self.send(code: LunaCommand.stopLiveStream, body: LunaLiveBody.stop, kind: .liveStream)
        }
    }

    // MARK: - 连接

    private func attach(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.log("TCP 已连上，发 preface")
                self.sendRaw(UCD2Encoder.tcpPreface)
                self.receiveLoop(connection)
            case .failed(let error):
                self.teardown(reason: "连接失败：\(error.localizedDescription)")
            case .cancelled:
                if !self.closeRequested { self.setState(.closed) }
            case .waiting(let error):
                self.log("网络等待中：\(error.localizedDescription)")
            default:
                break
            }
        }
    }

    private func startTimeout() {
        timeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.state.isReady else { return }
            self.teardown(reason: "握手超时，检查手机是否已连上相机 Wi-Fi")
        }
        timeoutWorkItem = item
        queue.asyncAfter(deadline: .now() + configuration.connectTimeout, execute: item)
    }

    private func receiveLoop(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                for frame in self.reassembler.append([UInt8](data)) {
                    self.handle(frame)
                }
            }
            if let error {
                self.teardown(reason: "接收失败：\(error.localizedDescription)")
                return
            }
            if isComplete {
                self.teardown(reason: "相机侧关闭了连接")
                return
            }
            if self.connection != nil {
                self.receiveLoop(connection)
            }
        }
    }

    private func teardown(reason: String) {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        if !reason.isEmpty { log(reason) }
        if closeRequested {
            setState(.closed)
        } else if case .failed = state {
            // 保留失败原因
        } else {
            setState(.failed(reason))
        }
    }

    // MARK: - 帧处理

    private func handle(_ frame: UCD2Frame) {
        switch frame.kind {
        case .heartbeat:
            // 第一条 type-5 就是 greeting，握手从这里开始
            if !didHandshake {
                didHandshake = true
                setState(.handshaking)
                log("收到 greeting，开始握手")
                startHeartbeat()
                sendHandshake()
            }
        case .message:
            guard let message = UCD2Message(frame: frame) else { return }
            handleMessage(message)
        case .media:
            mediaFrames += 1
            lastMediaSize = frame.payload.count
            if let sub = LunaMedia.substream(of: frame.payload) {
                substreamCounts[sub, default: 0] += 1
                if sub != LunaMedia.videoSubstream, sub != lastUnknownSubstream {
                    lastUnknownSubstream = sub
                    log("图传子流 \(String(format: "0x%02X", sub)) 未使用，载荷 \(UCD2.hex(frame.payload, limit: 24))")
                }
                let raw = onRawMedia
                if mediaFrames <= 4 { raw?(sub, frame.payload) }
            }
            guard let chunk = LunaMedia.videoChunk(from: frame.payload) else { return }
            videoFrames += 1
            videoBytes &+= chunk.count
            if videoFrames == 1 {
                log("收到第一个视频包：\(chunk.count) 字节，起始 \(UCD2.hex(chunk, limit: 12))")
            }
            let callback = onVideoChunk
            callback?(chunk)
        }
    }

    private func handleMessage(_ message: UCD2Message) {
        if message.isNotification {
            // 8208 带着裸 CameraCaptureStatus：相机按一下就录、按一下就停，靠它同步按钮状态
            if message.code == LunaCommand.notificationCaptureStatus,
               let status = LunaParser.captureStatus(message.body, nested: false) {
                deliverCaptureStatus(status)
            }
            return
        }

        let kind = pending.removeValue(forKey: message.requestID)
        logReply(message, kind: kind)

        guard message.isSuccess else {
            if message.isRejected {
                log("命令 \(message.code) 被拒绝 (id \(message.requestID))，回复 \(UCD2.hex(message.body, limit: 24))")
                if message.code == LunaCommand.startLiveStream {
                    // 主用那套编码参数被拒 → 让上层换备用参数再试一次
                    let refused = onLiveStreamRejected
                    DispatchQueue.main.async { refused?() }
                }
            }
            return
        }

        switch kind {
        case .some(.getAngle), .some(.setAngle):
            if let readback = LunaParser.gimbalResponse(message.body) {
                lastAngle = readback
                deliverAngle(readback)
            }
        case .some(.captureStatus):
            if let status = LunaParser.captureStatus(message.body, nested: true) {
                deliverCaptureStatus(status)
            }
        case .some(.captureAction):
            // 起停的回复只是 200；真实结果从状态里读，稍后主动问一次
            queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.requestCaptureStatus()
            }
        case .some(.liveStream):
            log("图传命令已受理")
        case .some(.other) where message.code == LunaCommand.startLiveStream:
            log("图传命令已受理")
        case .some(.authorization):
            if let status = LunaParser.authorizationStatus(message.body) {
                if status == 0 {
                    log("授权状态：已授权")
                    finishHandshake()
                } else {
                    log("授权状态：\(status)（需要在相机屏上确认，或用官方 App 先连一次）")
                    send(code: LunaCommand.requestAuthorization,
                         body: LunaBody.requestAuthorization,
                         kind: .other)
                    finishHandshake()
                }
            } else {
                finishHandshake()
            }
        default:
            break
        }
    }

    private func finishHandshake() {
        guard state != .ready else { return }
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        setState(.ready)
        log("链路就绪")
    }

    private func sendHandshake() {
        // cmd 8 要带字段：空正文的 GetOptions 实机上拿不到有效回复，
        // 而相机读到这几个字段才会把管线切到"拍摄视图"
        send(code: LunaCommand.getOptions, body: LunaOptionsBody.captureView, kind: .other)
        send(code: LunaCommand.getCaptureStatus, body: [], kind: .captureStatus)
        send(code: LunaCommand.checkAuthorization, body: [], kind: .authorization)
        // 有的固件对 cmd 39 不做回复，兜底 1.5 s 后直接视作就绪
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.state == .handshaking else { return }
            self.log("cmd 39 无回复，按已授权继续")
            self.finishHandshake()
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + configuration.heartbeatInterval,
                       repeating: configuration.heartbeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.connection != nil else { return }
            self.sequence &+= 1
            self.sendRaw(UCD2Encoder.heartbeat(sequence: self.sequence))
        }
        timer.resume()
        heartbeatTimer = timer
    }

    // MARK: - 发送

    private func send(code: UInt16, body: [UInt8], kind: PendingCommand) {
        guard connection != nil else { return }
        let id = requestID
        requestID = requestID == UCD2.identifierMask ? 1 : requestID + 1
        sequence &+= 1
        pending[id] = kind
        if pending.count > 32 {
            // 只保留最近的请求，避免长时间运行后字典无限增长
            let stale = pending.keys.sorted().dropLast(24)
            for key in stale { pending.removeValue(forKey: key) }
        }
        let frame = UCD2Encoder.message(sequence: sequence, code: code, body: body, requestID: id)
        sendRaw(frame)
    }

    private func sendRaw(_ bytes: [UInt8]) {
        guard let connection else { return }
        connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            if let error { self?.log("发送失败：\(error.localizedDescription)") }
        })
    }

    // MARK: - 状态与回调

    private func setState(_ newState: State) {
        guard state != newState else { return }
        state = newState
        let callback = onState
        DispatchQueue.main.async { callback?(newState) }
    }

    private func deliverAngle(_ readback: GimbalReadback) {
        let callback = onAngle
        DispatchQueue.main.async { callback?(readback) }
    }

    private func deliverCaptureStatus(_ status: CaptureStatus) {
        let callback = onCaptureStatus
        DispatchQueue.main.async { callback?(status) }
    }

    private func log(_ message: String) {
        let callback = onLog
        DispatchQueue.main.async { callback?(message) }
    }

    /// 回复日志。10 Hz 读角度、摇杆这类高频命令不记，只记和"能不能出图"相关的几条，
    /// 否则日志会被刷满，反而看不到关键信息。
    private func logReply(_ message: UCD2Message, kind: PendingCommand?) {
        switch kind {
        case .some(.getAngle), .some(.setAngle), .some(.move):
            return
        default:
            break
        }
        switch message.code {
        case LunaCommand.startLiveStream, LunaCommand.stopLiveStream,
             LunaCommand.getOptions, LunaCommand.setAccessCameraFileState,
             LunaCommand.checkAuthorization, LunaCommand.requestAuthorization:
            log("← cmd \(message.code) 回复 \(UCD2.hex(message.body, limit: 32))")
        default:
            break
        }
    }

    private func releaseOnClose() {
        guard state.isReady, connection != nil else { return }
        let frame = UCD2Encoder.message(
            sequence: sequence,
            code: LunaCommand.gimbalControl,
            body: LunaGimbalBody.move(horizontal: 0, vertical: 0),
            requestID: 1
        )
        sendRaw(frame)
    }
}
