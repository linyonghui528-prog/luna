import CoreMotion
import Foundation
import LunaMotionCore

/// CoreMotion 的最小封装：只取姿态四元数，交给 `AttitudeMapper` 换成角度。
final class MotionSource {
    private let manager = CMMotionManager()

    /// 回调固定送到主队列，调用方不用再切线程。
    var onAttitude: ((Quaternion, TimeInterval) -> Void)?

    /// 最近一帧姿态，校准按钮直接用，不必等下一次回调。
    private(set) var latestQuaternion: Quaternion?

    var isAvailable: Bool { manager.isDeviceMotionAvailable }
    var isRunning: Bool { manager.isDeviceMotionActive }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        // xArbitraryZVertical：yaw 零点任意、Z 轴对重力，适合"举着手机当遥控器"，
        // 零点由 App 内的校准按钮即时确定。
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let q = motion.attitude.quaternion
            let quaternion = Quaternion(x: q.x, y: q.y, z: q.z, w: q.w)
            self.latestQuaternion = quaternion
            self.onAttitude?(quaternion, motion.timestamp)
        }
    }

    func stop() {
        guard manager.isDeviceMotionActive else { return }
        manager.stopDeviceMotionUpdates()
    }
}
