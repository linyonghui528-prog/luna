import Foundation

public enum ControlMode: String, CaseIterable, Identifiable, Sendable {
    /// 摇杆速度 + 角度反馈的闭环：实测最平滑（云台抖动 0.7–1 deg/s）。
    case velocity
    /// 30 Hz 绝对角度流：定位直接，但固件把每帧 SET 都当一次起步-停止，会按发送率抖。
    case absolute

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .velocity: return "速度闭环（推荐）"
        case .absolute: return "绝对角度"
        }
    }
}

public struct GimbalCommand: Equatable, Sendable {
    public var horizontal: Int
    public var vertical: Int

    public init(horizontal: Int, vertical: Int) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    public static let stopped = GimbalCommand(horizontal: 0, vertical: 0)

    public var isStopped: Bool { horizontal == 0 && vertical == 0 }
}

public struct ControllerConfiguration: Sendable {
    public var mode: ControlMode = .velocity

    /// 摇杆单位 → 角速度的实测标定：pan 约 0.635–0.75 deg/s 每单位，tilt 约 0.54–0.64。
    public var panDegPerSecondPerUnit = 0.72
    public var tiltDegPerSecondPerUnit = 0.60

    /// 位置误差项增益（1/s），实测 4/s 跟踪最稳。
    public var positionGainPerSecond = 4.0
    /// 角加速度前馈时域，实测 0.23 s 最贴合电机一阶响应。
    public var feedForwardSeconds = 0.23
    /// 角度死区，低于此误差不追。
    public var deadbandDeg = 0.6

    public var maxUnits = 60.0
    /// 摇杆斜率限制：避免手猛转时云台被一脚踹出去。
    public var maxUnitsPerSecond = 240.0

    public var poseStaleSeconds: TimeInterval = 0.20
    /// 丢角度读数超过这个时间就停（社区实测：宁可停，也不能让云台按旧值跑）。
    public var angleStaleSeconds: TimeInterval = 0.30

    /// 绝对模式下目标变化小于此值就不发，省带宽也省电机。
    public var absoluteStepDeg = 0.35
    /// 离机械限位留多少余量。
    public var reachMarginDeg = 1.5

    public var invertPan = false
    public var invertTilt = false

    public init() {}
}

public enum ControllerOutput: Equatable {
    case stick(GimbalCommand)
    case angle(yaw: Double, pitch: Double)
    /// 无需发新指令（姿态失效、目标未变、或已停住）。
    case idle
}

public final class GimbalController {
    public var configuration: ControllerConfiguration

    public private(set) var lastStick = GimbalCommand.stopped
    public private(set) var lastSentAngle: (yaw: Double, pitch: Double)?
    public private(set) var isHolding = false

    private var panOutput = 0.0
    private var tiltOutput = 0.0

    public init(configuration: ControllerConfiguration = ControllerConfiguration()) {
        self.configuration = configuration
    }

    public struct Input {
        public var pose: PoseSample?
        public var rates: PoseRates
        public var poseAge: TimeInterval
        public var cameraYaw: Double?
        public var cameraPitch: Double?
        public var cameraAngleAge: TimeInterval
        public var dt: TimeInterval

        public init(
            pose: PoseSample?,
            rates: PoseRates = .zero,
            poseAge: TimeInterval = 0,
            cameraYaw: Double? = nil,
            cameraPitch: Double? = nil,
            cameraAngleAge: TimeInterval = .infinity,
            dt: TimeInterval
        ) {
            self.pose = pose
            self.rates = rates
            self.poseAge = poseAge
            self.cameraYaw = cameraYaw
            self.cameraPitch = cameraPitch
            self.cameraAngleAge = cameraAngleAge
            self.dt = dt
        }
    }

    /// 回中、重连之后调用：清掉内部积分与上一次目标。
    public func reset() {
        panOutput = 0
        tiltOutput = 0
        lastStick = .stopped
        lastSentAngle = nil
        isHolding = false
    }

    /// 松手 / 断开前的释放指令。
    public func stop() -> GimbalCommand {
        panOutput = 0
        tiltOutput = 0
        lastStick = .stopped
        isHolding = false
        return .stopped
    }

    public func step(_ input: Input) -> ControllerOutput {
        switch configuration.mode {
        case .velocity: return stepVelocity(input)
        case .absolute: return stepAbsolute(input)
        }
    }

    // MARK: - 速度闭环

    private func stepVelocity(_ input: Input) -> ControllerOutput {
        let dt = min(0.1, max(1.0 / 240.0, input.dt))
        let config = configuration

        // 姿态失效：斜坡收到 0，让云台停住而不是突然刹死。
        guard let pose = input.pose, input.poseAge <= config.poseStaleSeconds else {
            let decay = config.maxUnitsPerSecond * dt
            panOutput = approach(panOutput, 0, decay)
            tiltOutput = approach(tiltOutput, 0, decay)
            isHolding = true
            return .stick(quantize())
        }

        // 没有角度读数就没法闭环，直接停（实测：续跑会越跑越偏）。
        guard let cameraYaw = input.cameraYaw,
              input.cameraAngleAge <= config.angleStaleSeconds
        else {
            return .stick(triggerStop())
        }

        let cameraPitch = input.cameraPitch ?? 0
        let yawError = pose.yawDeg - cameraYaw
        let pitchError = pose.pitchDeg - cameraPitch

        // 目标角速度 = 头部角速度 + 加速度前馈 + 位置误差修正
        let desiredYawRate = input.rates.yawDegPerSecond
            + input.rates.yawAccelDegPerSecondSquared * config.feedForwardSeconds
            + config.positionGainPerSecond * deadband(yawError, band: config.deadbandDeg)
        let desiredPitchRate = input.rates.pitchDegPerSecond
            + input.rates.pitchAccelDegPerSecondSquared * config.feedForwardSeconds
            + config.positionGainPerSecond * deadband(pitchError, band: config.deadbandDeg)

        var panUnits = desiredYawRate / config.panDegPerSecondPerUnit
        var tiltUnits = desiredPitchRate / config.tiltDegPerSecondPerUnit

        if config.invertPan { panUnits = -panUnits }
        if config.invertTilt { tiltUnits = -tiltUnits }

        // 先夹到协议允许的摇杆范围，限位判断才基于真正会下发的量。
        panUnits = max(-config.maxUnits, min(config.maxUnits, panUnits))
        tiltUnits = max(-config.maxUnits, min(config.maxUnits, tiltUnits))

        // 限位保护：下一步会撞缺口/上下限，就把该轴清零。机械限位撞一次就够心疼了。
        let predictedYaw = cameraYaw + panUnits * config.panDegPerSecondPerUnit * dt
        if validYawDirection(current: cameraYaw, predicted: predictedYaw, command: panUnits) == false {
            panUnits = 0
        }
        let predictedPitch = cameraPitch + tiltUnits * config.tiltDegPerSecondPerUnit * dt
        if (predictedPitch > LunaReach.pitchMaxDeg - config.reachMarginDeg && tiltUnits > 0)
            || (predictedPitch < LunaReach.pitchMinDeg + config.reachMarginDeg && tiltUnits < 0) {
            tiltUnits = 0
        }

        let maxDelta = config.maxUnitsPerSecond * dt
        panOutput = approach(panOutput, panUnits, maxDelta)
        tiltOutput = approach(tiltOutput, tiltUnits, maxDelta)
        isHolding = false

        // 速度模式每帧都回一条（哪怕是 0），停手时要把 0 真的发出去。
        return .stick(quantize())
    }

    private func validYawDirection(current: Double, predicted: Double, command: Double) -> Bool {
        guard abs(command) > 0.01 else { return true }
        let reachableNow = LunaReach.isYawReachable(current, margin: configuration.reachMarginDeg)
        let reachableNext = LunaReach.isYawReachable(predicted, margin: configuration.reachMarginDeg)
        // 现在就在缺口里（刚被推过去），只允许往回走。
        if !reachableNow { return reachableNext }
        return reachableNext || !crossesGap(from: current, to: predicted)
    }

    private func crossesGap(from current: Double, to predicted: Double) -> Bool {
        let a = LunaReach.wrapYaw(current)
        let b = LunaReach.wrapYaw(predicted)
        let mid = LunaReach.wrapYaw((a + b) / 2)
        return !LunaReach.isYawReachable(mid, margin: configuration.reachMarginDeg)
    }

    // MARK: - 绝对角度

    private func stepAbsolute(_ input: Input) -> ControllerOutput {
        guard let pose = input.pose, input.poseAge <= configuration.poseStaleSeconds else {
            return .idle
        }
        var yaw = pose.yawDeg
        if configuration.invertPan { yaw = -yaw }
        var pitch = pose.pitchDeg
        if configuration.invertTilt { pitch = -pitch }

        let targetYaw = LunaReach.clampYaw(yaw, margin: configuration.reachMarginDeg)
        let targetPitch = LunaReach.clampPitch(pitch)

        if let last = lastSentAngle,
           abs(LunaReach.wrapYaw(targetYaw - last.yaw)) < configuration.absoluteStepDeg,
           abs(targetPitch - last.pitch) < configuration.absoluteStepDeg {
            return .idle
        }
        lastSentAngle = (targetYaw, targetPitch)
        return .angle(yaw: targetYaw, pitch: targetPitch)
    }

    // MARK: - 工具

    private func triggerStop() -> GimbalCommand {
        panOutput = 0
        tiltOutput = 0
        isHolding = true
        lastStick = .stopped
        return .stopped
    }

    private func quantize() -> GimbalCommand {
        let horizontal = Int(panOutput.rounded())
        let vertical = Int(tiltOutput.rounded())
        let command = GimbalCommand(
            horizontal: max(-Int(configuration.maxUnits), min(Int(configuration.maxUnits), horizontal)),
            vertical: max(-Int(configuration.maxUnits), min(Int(configuration.maxUnits), vertical))
        )
        lastStick = command
        return command
    }

    private func deadband(_ value: Double, band: Double) -> Double {
        guard abs(value) > band else { return 0 }
        return value > 0 ? value - band : value + band
    }

    private func approach(_ value: Double, _ target: Double, _ maxDelta: Double) -> Double {
        value + max(-maxDelta, min(maxDelta, target - value))
    }
}
