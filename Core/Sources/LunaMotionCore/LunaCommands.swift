import Foundation

/// Luna Ultra 控制链路上用到的那几条命令，正文按社区实机验证的字节规则构造。
///
/// 证据层级（沿用 OpenInstaCine 的标注习惯）：
/// - `226 MOVE / SET_ANGLE / GET_ANGLE`、`118 唤醒云台`：实机验证过的字节。
/// - `39 CHECK_AUTHORIZATION`：只有"状态 0 已授权 / 1 待批准"这一层结论，
///   请求正文的字段布局未经证实，因此本原型只发空正文并读取回复的 field 1。
public enum LunaCommand {
    public static let startLiveStream: UInt16 = 1
    public static let stopLiveStream: UInt16 = 2
    public static let startCapture: UInt16 = 4
    public static let stopCapture: UInt16 = 5
    public static let getOptions: UInt16 = 8
    public static let getCaptureStatus: UInt16 = 15
    public static let checkAuthorization: UInt16 = 39
    public static let requestAuthorization: UInt16 = 86
    public static let setAccessCameraFileState: UInt16 = 118
    public static let gimbalControl: UInt16 = 226

    /// 相机主动推送的拍摄状态（裸 `CameraCaptureStatus`，不带 requestID）。
    public static let notificationCaptureStatus: UInt16 = 8208

    public enum GimbalAction: UInt64 {
        case move = 1
        case backCenter = 2
        case flip = 3
        case calibrate = 4
        case setAngle = 5
        case getAngle = 6
    }
}

// MARK: - cmd 226 正文

public enum LunaGimbalBody {
    /// 摇杆速度指令。
    ///
    /// 线上字节：`08 01 | 12 <len> | [field1 = vertical sint32][field2 = horizontal sint32] | 20 04`
    /// 尾部的 `20 04` 与社区实现（Luna-Ultra-Monitor、LunaPods-Studio）一致，
    /// 缺失时部分固件不动，因此照抄。
    public static func move(horizontal: Int, vertical: Int) -> [UInt8] {
        var nested = ProtoWriter()
        nested.sint32Field(1, Int32(clamped(command: vertical)))
        nested.sint32Field(2, Int32(clamped(command: horizontal)))

        var out: [UInt8] = []
        var action = ProtoWriter()
        action.varintField(1, LunaCommand.GimbalAction.move.rawValue)
        out.append(contentsOf: action.bytes)
        out.append(0x12)
        out.append(UInt8(nested.bytes.count))
        out.append(contentsOf: nested.bytes)
        out.append(0x20)
        out.append(0x04)
        return out
    }

    /// 绝对角度：`08 05 | 2a <len> | Angle{roll=1, pitch=2, yaw=3}`，单位度。
    /// 云台相对手柄坐标系，yaw 右转为正、pitch 上抬为正、roll 恒读 0。
    /// 固件拒绝 yaw 超出 -180…180 的目标（回复 grf=0 且不动）。
    public static func setAngle(roll: Double, pitch: Double, yaw: Double) -> [UInt8] {
        var angle = ProtoWriter()
        angle.floatField(1, Float(roll))
        angle.floatField(2, Float(pitch))
        angle.floatField(3, Float(yaw))

        var out: [UInt8] = []
        var action = ProtoWriter()
        action.varintField(1, LunaCommand.GimbalAction.setAngle.rawValue)
        out.append(contentsOf: action.bytes)
        out.append(0x2A)
        out.append(UInt8(angle.bytes.count))
        out.append(contentsOf: angle.bytes)
        return out
    }

    /// `08 06`
    public static let getAngle: [UInt8] = {
        var w = ProtoWriter()
        w.varintField(1, LunaCommand.GimbalAction.getAngle.rawValue)
        return w.bytes
    }()

    /// `08 02`
    public static let backCenter: [UInt8] = {
        var w = ProtoWriter()
        w.varintField(1, LunaCommand.GimbalAction.backCenter.rawValue)
        return w.bytes
    }()

    /// `08 03`
    public static let flip: [UInt8] = {
        var w = ProtoWriter()
        w.varintField(1, LunaCommand.GimbalAction.flip.rawValue)
        return w.bytes
    }()

    static func clamped(command: Int) -> Int {
        max(-60, min(60, command))
    }
}

// MARK: - cmd 4 / 5 录制

/// `insta360.messages.CaptureMode`：开始/停止录制时带的模式。
///
/// 只有 `normal = 1` 在实机上被反复验证过；`slowMotion / pureVideo` 取自反编译枚举，
/// 需要相机当前处于对应拍摄模式才会被接受，因此 App 默认只用 normal。
public enum LunaCaptureMode: Int, CaseIterable, Sendable {
    case normal = 1
    case slowMotion = 9
    case pureVideo = 11

    public var title: String {
        switch self {
        case .normal: return "普通录像"
        case .slowMotion: return "慢动作"
        case .pureVideo: return "纯视频"
        }
    }
}

public enum LunaCaptureBody {
    /// `StartCapture { CaptureMode mode = 1 }` → 普通录像就是 `08 01`。
    ///
    /// 注意：这条命令启动的是"相机当前拍摄模式下的拍摄"。相机停在拍照模式时，
    /// 它拍的是一张照片，不是视频——所以 App 里把返回的 state 显示出来，用状态判断实际发生了什么。
    public static func start(mode: LunaCaptureMode = .normal) -> [UInt8] {
        var writer = ProtoWriter()
        writer.varintField(1, UInt64(mode.rawValue))
        return writer.bytes
    }

    /// `StopCapture { ExtraMetadata extra_metadata = 1; CaptureMode mode = 2 }` → 普通录像就是 `10 01`。
    /// 模式在 field 2，和 Start 的 field 1 不一样，写错相机会拒绝。
    public static func stop(mode: LunaCaptureMode = .normal) -> [UInt8] {
        var writer = ProtoWriter()
        writer.varintField(2, UInt64(mode.rawValue))
        return writer.bytes
    }
}

/// `insta360.messages.CameraCaptureStatus` 的可读快照。
public struct CaptureStatus: Equatable, Sendable {
    /// 1 = 正在录制；0 = 待机；4 = 单张拍摄中；2 = 延时摄影…
    public let state: Int
    /// 已录制/已拍摄秒数（field 2），相机不报时为 nil。
    public let seconds: Int?
    /// 连拍张数（field 3）。
    public let shots: Int?

    public init(state: Int, seconds: Int? = nil, shots: Int? = nil) {
        self.state = state
        self.seconds = seconds
        self.shots = shots
    }

    public static let idle = CaptureStatus(state: 0)

    /// 相机空闲的状态码。
    ///
    /// `0` 是正常待机；`8`（`SETTINGS_NEW_VALUE`）是改设置时的过渡态——它也在"没在录"，
    /// 只判 `!= 0` 会导致在相机上调一下参数、App 的按钮就变成"停止录制"。
    public static let idleStates: Set<Int> = [0, 8]

    /// 有没有在录（在写文件也算忙）。
    public var isRecording: Bool { !Self.idleStates.contains(state) }

    public var title: String {
        switch state {
        case 0: return "待机"
        case 1: return "录制中"
        case 2: return "延时摄影"
        case 4: return "拍照中"
        case 8: return "设置同步中"
        case 9: return "HDR 拍摄"
        case 11: return "静止延时"
        case 12: return "间隔录像"
        case 18: return "循环录制"
        case 20: return "FPV 录制"
        case 21: return "电影模式录制"
        case 22: return "慢动作"
        case 23: return "自拍录制"
        case 24: return "纯视频录制"
        default: return "状态 \(state)"
        }
    }

    /// `mm:ss`，超过一小时给 `h:mm:ss`。
    public var elapsedText: String? {
        guard let seconds, seconds >= 0 else { return nil }
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - 其他正文

public enum LunaBody {
    /// cmd 118 `{1:5}`：切到拍摄视图，顺带唤醒云台；`{1:1}` 是媒体库态。
    public static let wakeGimbal: [UInt8] = [0x08, 0x05]
    /// cmd 118 `{1:1}`
    public static let mediaLibrary: [UInt8] = [0x08, 0x01]
    /// cmd 86 `{1:1}`：请求授权，机主在相机屏上点确认。
    public static let requestAuthorization: [UInt8] = [0x08, 0x01]
    /// cmd 1：直播推流请求（体感控制不需要图传，留着是为了以后接监看）。
    public static let startLiveStream: [UInt8] = [
        0x10, 0x01, 0x20, 0x80, 0xF7, 0x02, 0x38, 0x2B, 0x50, 0x0E, 0x60, 0x01,
    ]
}

/// cmd 8 `GetOptions` 的请求正文。
///
/// 空正文的 cmd 8 在实机上拿不到有效回复，社区实现都是带一组字段去问。
/// 开图传前问一遍"拍摄视图 + 拍摄状态 + 预览配置"，相机才会真的把预览管线拉起来。
public enum LunaOptionsBody {
    /// `08 30 08 0F 08 0B`：field 1 连续三次（48 / 15 / 11）
    public static let captureView: [UInt8] = [0x08, 0x30, 0x08, 0x0F, 0x08, 0x0B]
    /// `08 1E`：field 1 = 30，问固件版本
    public static let firmware: [UInt8] = [0x08, 0x1E]
}

// MARK: - 回复解析

public struct GimbalReadback: Equatable {
    /// 1 = 还在趋近目标或目标不可达；0 = 已到位。SET 被接受时也会带 1 和移动前的位姿。
    public let resultFlag: Int
    public let roll: Double
    public let pitch: Double
    public let yaw: Double

    public init(resultFlag: Int, roll: Double, pitch: Double, yaw: Double) {
        self.resultFlag = resultFlag
        self.roll = roll
        self.pitch = pitch
        self.yaw = yaw
    }

    public static let zero = GimbalReadback(resultFlag: 0, roll: 0, pitch: 0, yaw: 0)
}

public enum LunaParser {
    /// `GimbalControlResp { int32 grf = 1; float roll = 2; float pitch = 3; float yaw = 4 }`
    public static func gimbalResponse(_ body: [UInt8]) -> GimbalReadback? {
        guard !body.isEmpty else { return nil }
        var reader = ProtoReader(body)
        var flag = 0
        var roll = 0.0, pitch = 0.0, yaw = 0.0
        var sawAny = false
        while let next = reader.next() {
            switch next.field {
            case 1: flag = next.value.asInt ?? 0
            case 2: roll = Double(next.value.asFloat ?? 0)
            case 3: pitch = Double(next.value.asFloat ?? 0)
            case 4: yaw = Double(next.value.asFloat ?? 0)
            default: break
            }
            sawAny = true
        }
        return sawAny ? GimbalReadback(resultFlag: flag, roll: roll, pitch: pitch, yaw: yaw) : nil
    }

    /// cmd 39 的回复：field 1 状态，0 已授权、1 待批准。
    public static func authorizationStatus(_ body: [UInt8]) -> Int? {
        var reader = ProtoReader(body)
        while let next = reader.next() {
            if next.field == 1 { return next.value.asInt }
        }
        return nil
    }

    /// 拍摄状态。
    ///
    /// 两种到达方式不一样：
    /// - `cmd 15` 的回复是 `GetCurrentCaptureStatusResp { CameraCaptureStatus status = 1 }`，**套一层** field 1；
    /// - 通知 8208 直接就是裸 `CameraCaptureStatus`。
    /// 解析不清这两种形态，读出来的永远是"待机"。
    public static func captureStatus(_ body: [UInt8], nested: Bool = true) -> CaptureStatus? {
        var payload = body
        if nested {
            var outer = ProtoReader(body)
            var inner: [UInt8]?
            while let next = outer.next() {
                if next.field == 1, case .bytes(let bytes) = next.value { inner = bytes }
            }
            guard let unwrapped = inner else { return nil }
            payload = unwrapped
        }

        var reader = ProtoReader(payload)
        var state: Int?
        var seconds: Int?
        var shots: Int?
        while let next = reader.next() {
            switch next.field {
            case 1: state = next.value.asInt
            case 2: seconds = next.value.asInt
            case 3: shots = next.value.asInt
            default: break
            }
        }
        guard let state else { return nil }
        return CaptureStatus(state: state, seconds: seconds, shots: shots)
    }
}

// MARK: - 可达范围

/// 实测可达范围（固件 1.1.15 / 1.2.7，Roll Lock 模式）。
public enum LunaReach {
    /// pitch 实测 -57.3°…+90°
    public static let pitchMinDeg = -57.0
    public static let pitchMaxDeg = 89.5
    /// yaw 是一段约 293° 的圆弧：约 -125.4° 经 ±180/0 到 -58.5°，中间有硬停止缺口。
    public static let yawGapMinDeg = -125.4
    public static let yawGapMaxDeg = -58.5
    /// 解缠后的合法读数区间
    public static let yawUnwrapMinDeg = -91.5
    public static let yawUnwrapMaxDeg = 268.5

    public static func clampPitch(_ value: Double) -> Double {
        min(pitchMaxDeg, max(pitchMinDeg, value))
    }

    /// 折到 -180…180，并判断是否落在硬停止缺口里。
    public static func wrapYaw(_ value: Double) -> Double {
        var v = value.truncatingRemainder(dividingBy: 360)
        if v > 180 { v -= 360 }
        if v < -180 { v += 360 }
        return v
    }

    /// 缺口两侧各留 `margin` 度的余量：余量是把缺口"撑大"，不是缩小，
    /// 这样云台不会贴着机械限位走。
    public static func isYawReachable(_ yaw: Double, margin: Double = 1.0) -> Bool {
        let v = wrapYaw(yaw)
        return !(v > yawGapMinDeg - margin && v < yawGapMaxDeg + margin)
    }

    /// 把目标 yaw 拉回可达区间；落在缺口（含余量）里就贴到最近一侧。
    public static func clampYaw(_ yaw: Double, margin: Double = 1.0) -> Double {
        let v = wrapYaw(yaw)
        guard !isYawReachable(v, margin: margin) else { return v }
        let lowerEdge = yawGapMinDeg - margin
        let upperEdge = yawGapMaxDeg + margin
        let toLowerEdge = abs(v - lowerEdge)
        let toUpperEdge = abs(v - upperEdge)
        return toLowerEdge < toUpperEdge ? wrapYaw(lowerEdge) : wrapYaw(upperEdge)
    }

    /// 从 `current` 出发朝 `target` 走最短弧，避免 SET 跨越缺口。
    public static func shortestArcTarget(from current: Double, to target: Double) -> Double {
        var delta = wrapYaw(target - current)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return wrapYaw(current + delta)
    }
}

// MARK: - cmd 1 / 2 图传（监视器）

/// 图传启停。
///
/// 打开监视器要按这个顺序：先 `cmd 118 {1:5}` 让相机切到拍摄视图（不切就没有图传），
/// 再 `cmd 1` 打开编码器。`cmd 1` 的正文是编码参数，社区实现给了两套：
/// 主用一套（`field4=48000` 码率、`field7=43`、`field10=14`、`field12=1`），
/// 相机拒绝时退回另一套（`field6=40 field7=9 field8=1 field9=40 field10=18`）。
/// 关闭用 `cmd 2` 空正文。
public enum LunaLiveBody {
    /// `10 01 20 80 f7 02 38 2b 50 0e 60 01`
    public static let startPrimary: [UInt8] = {
        var w = ProtoWriter()
        w.varintField(2, 1)        // 打开
        w.varintField(4, 48_000)   // 码率上限
        w.varintField(7, 43)
        w.varintField(10, 14)
        w.varintField(12, 1)
        return w.bytes
    }()

    /// `10 01 30 28 38 09 40 01 48 28 50 12`
    public static let startFallback: [UInt8] = {
        var w = ProtoWriter()
        w.varintField(2, 1)
        w.varintField(6, 40)
        w.varintField(7, 9)
        w.varintField(8, 1)
        w.varintField(9, 40)
        w.varintField(10, 18)
        return w.bytes
    }()

    /// `cmd 2` 空正文
    public static let stop: [UInt8] = []
}

/// 图传媒体帧的内层头。
///
/// 线上：`payload[0]` 是子流编号，`0x20` 为视频；`payload[1..8]` 是 8 字节附加信息；
/// `payload[9...]` 才是 Annex-B 码流。
public enum LunaMedia {
    public static let videoSubstream: UInt8 = 0x20
    public static let headerLength = 9

    /// 剥掉内层头，得到裸 H.264/H.265 码流；不是视频子流时返回 nil。
    public static func videoChunk(from payload: [UInt8]) -> [UInt8]? {
        guard payload.count > headerLength else { return nil }
        guard payload[0] == videoSubstream else { return nil }
        return Array(payload[headerLength...])
    }

    /// 子流编号，日志用。
    public static func substream(of payload: [UInt8]) -> UInt8? {
        payload.first
    }
}
