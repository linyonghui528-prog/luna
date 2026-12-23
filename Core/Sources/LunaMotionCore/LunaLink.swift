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
            self.setState(.connecting)
            self.log("连接 \(self.configuration.host):\(self.configuration.port)")

            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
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

    /// 打开图传：先 cmd 118 `{1:5}` 切拍摄视图，0.3 s 后 cmd 1 开编码器。
    ///
    /// `fallback = true` 时用另一套编码参数（相机拒绝主用那套时退到这里）。
    public func startLiveStream(fallback: Bool = false) {
        queue.async { [weak self] in
            guard let self, self.state.isReady else { return }
            self.send(code: LunaCommand.setAccessCameraFileState, body: LunaBody.wakeGimbal, kind: .other)
            self.queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.state.isReady else { return }
                self.log(fallback ? "打开图传（备用参数）" : "打开图传")
                self.send(code: LunaCommand.startLiveStream,
                          body: fallback ? LunaLiveBody.startFallback : LunaLiveBody.startPrimary,
                          kind: .liveStream)
            }
        }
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
            guard let chunk = LunaMedia.videoChunk(from: frame.payload) else {
                // 其他子流（缩略图、音频等）本原型不用，只在第一次出现时记一笔
                if let sub = LunaMedia.substream(of: frame.payload), sub != lastUnknownSubstream {
                    lastUnknownSubstream = sub
                    log("图传子流 \(String(format: "0x%02X", sub)) 未使用")
                }
                return
            }
            videoBytes &+= chunk.count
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

        guard message.isSuccess else {
            if message.isRejected {
                log("命令 \(message.code) 被拒绝 (id \(message.requestID))")
                if kind == .liveStream, message.code == LunaCommand.startLiveStream {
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
        send(code: LunaCommand.getOptions, body: [], kind: .other)
        send(code: LunaCommand.getCaptureStatus, body: [], kind: .captureStatus)
        send(code: LunaCommand.setAccessCameraFileState, body: LunaBody.wakeGimbal, kind: .other)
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
