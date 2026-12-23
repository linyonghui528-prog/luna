import Foundation

/// 单位四元数（与 CoreMotion `CMAttitude.quaternion` 一一对应）。
public struct Quaternion: Equatable {
    public var x: Double
    public var y: Double
    public var z: Double
    public var w: Double

    public init(x: Double, y: Double, z: Double, w: Double) {
        self.x = x
        self.y = y
        self.z = z
        self.w = w
    }

    public static let identity = Quaternion(x: 0, y: 0, z: 0, w: 1)

    /// v' = q · v · q⁻¹，省掉 q⁻¹ 的构造（单位四元数取其共轭）。
    public func rotate(_ v: (x: Double, y: Double, z: Double)) -> (x: Double, y: Double, z: Double) {
        let tx = 2 * (y * v.z - z * v.y)
        let ty = 2 * (z * v.x - x * v.z)
        let tz = 2 * (x * v.y - y * v.x)
        return (
            v.x + w * tx + (y * tz - z * ty),
            v.y + w * ty + (z * tx - x * tz),
            v.z + w * tz + (x * ty - y * tx)
        )
    }
}

public struct PoseSample: Equatable {
    /// 采样时刻（秒，单调时钟）
    public var timestamp: TimeInterval
    public var yawDeg: Double
    public var pitchDeg: Double

    public init(timestamp: TimeInterval, yawDeg: Double, pitchDeg: Double) {
        self.timestamp = timestamp
        self.yawDeg = yawDeg
        self.pitchDeg = pitchDeg
    }
}

public struct PoseRates: Equatable {
    public var yawDegPerSecond: Double = 0
    public var pitchDegPerSecond: Double = 0
    public var yawAccelDegPerSecondSquared: Double = 0
    public var pitchAccelDegPerSecondSquared: Double = 0

    public static let zero = PoseRates()

    public init(
        yawDegPerSecond: Double = 0,
        pitchDegPerSecond: Double = 0,
        yawAccelDegPerSecondSquared: Double = 0,
        pitchAccelDegPerSecondSquared: Double = 0
    ) {
        self.yawDegPerSecond = yawDegPerSecond
        self.pitchDegPerSecond = pitchDegPerSecond
        self.yawAccelDegPerSecondSquared = yawAccelDegPerSecondSquared
        self.pitchAccelDegPerSecondSquared = pitchAccelDegPerSecondSquared
    }
}

/// 姿态 → 角度映射。
///
/// 手机背面朝向就是"看的方向"，设备坐标系里恒为 `(0, 0, -1)`，
/// 所以横握、竖握都走同一套公式；需要时用 `swapAxes` 交换两个轴。
public struct AttitudeMapper {
    public var swapAxes = false
    public var invertYaw = false
    public var invertPitch = false
    private var yawZero = 0.0
    private var pitchZero = 0.0

    public init() {}

    /// 未校准的绝对角度：右转为正、上抬为正。
    /// 正前方 `(0, 0, -1)` 处 yaw=0；右偏时 f.x > 0 → yaw > 0。
    public func rawAngles(_ q: Quaternion) -> (yaw: Double, pitch: Double) {
        let f = q.rotate((x: 0, y: 0, z: -1))
        var yaw = atan2(f.x, -f.z) * 180 / .pi
        var pitch = asin(max(-1, min(1, f.y))) * 180 / .pi
        if swapAxes { swap(&yaw, &pitch) }
        return (yaw, pitch)
    }

    /// 校准后的相对角度（零位 = 校准那一刻的朝向）。
    public func mapped(_ q: Quaternion) -> (yaw: Double, pitch: Double) {
        let raw = rawAngles(q)
        var yaw = raw.yaw - yawZero
        if yaw > 180 { yaw -= 360 }
        if yaw < -180 { yaw += 360 }
        let pitch = raw.pitch - pitchZero
        return (
            invertYaw ? -yaw : yaw,
            invertPitch ? -pitch : pitch
        )
    }

    /// 以当前姿态为零位。云台本身不动，只是把"此刻方向"记成目标方向的起点。
    public mutating func calibrate(_ q: Quaternion) {
        let raw = rawAngles(q)
        yawZero = raw.yaw
        pitchZero = raw.pitch
    }

    public mutating func resetCalibration() {
        yawZero = 0
        pitchZero = 0
    }
}

/// 角度滑窗：用 300 ms 内的最小二乘斜率求角速度，用相邻两窗斜率差求角加速度。
/// 单帧差分噪声太大，直接喂给速度环会让云台抖。
public struct PoseKinematics {
    public var windowSeconds: TimeInterval
    public var maxAgeSeconds: TimeInterval

    private var samples: [PoseSample] = []
    private var previousRate: (yaw: Double, pitch: Double, time: TimeInterval)?

    public init(windowSeconds: TimeInterval = 0.30, maxAgeSeconds: TimeInterval = 0.45) {
        self.windowSeconds = windowSeconds
        self.maxAgeSeconds = maxAgeSeconds
    }

    public mutating func reset() {
        samples.removeAll()
        previousRate = nil
    }

    public mutating func push(_ sample: PoseSample) {
        samples.append(sample)
        let cutoff = sample.timestamp - maxAgeSeconds
        if let firstFresh = samples.firstIndex(where: { $0.timestamp >= cutoff }), firstFresh > 0 {
            samples.removeFirst(firstFresh)
        }
        if samples.count > 240 { samples.removeFirst(samples.count - 240) }
    }

    /// 最新样本；与 `now` 的时差超过 `maxAge` 视为失效（手放下了、或 App 被切走）。
    public func sample(now: TimeInterval, maxAge: TimeInterval) -> PoseSample? {
        guard let last = samples.last, now - last.timestamp <= maxAge else { return nil }
        return last
    }

    public mutating func rates(at now: TimeInterval) -> PoseRates {
        let windowStart = now - windowSeconds
        let window = samples.filter { $0.timestamp >= windowStart }
        guard window.count >= 3, let last = window.last else {
            return .zero
        }

        let slope = slope(window)
        var yawAccel = 0.0
        var pitchAccel = 0.0
        if let previous = previousRate {
            let dt = max(0.03, min(0.25, last.timestamp - previous.time))
            yawAccel = (slope.yaw - previous.yaw) / dt
            pitchAccel = (slope.pitch - previous.pitch) / dt
        }
        previousRate = (yaw: slope.yaw, pitch: slope.pitch, time: last.timestamp)

        return PoseRates(
            yawDegPerSecond: slope.yaw,
            pitchDegPerSecond: slope.pitch,
            yawAccelDegPerSecondSquared: yawAccel,
            pitchAccelDegPerSecondSquared: pitchAccel
        )
    }

    private func slope(_ window: [PoseSample]) -> (yaw: Double, pitch: Double) {
        let n = Double(window.count)
        let meanT = window.reduce(0) { $0 + $1.timestamp } / n
        let meanYaw = window.reduce(0) { $0 + $1.yawDeg } / n
        let meanPitch = window.reduce(0) { $0 + $1.pitchDeg } / n

        var covarianceT = 0.0
        var covarianceYaw = 0.0
        var covariancePitch = 0.0
        for sample in window {
            let dt = sample.timestamp - meanT
            covarianceT += dt * dt
            covarianceYaw += dt * (sample.yawDeg - meanYaw)
            covariancePitch += dt * (sample.pitchDeg - meanPitch)
        }
        guard covarianceT > 1e-9 else { return (yaw: 0, pitch: 0) }
        return (yaw: covarianceYaw / covarianceT, pitch: covariancePitch / covarianceT)
    }
}
