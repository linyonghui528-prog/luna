import XCTest
@testable import LunaMotionCore

final class GimbalControllerTests: XCTestCase {
    private let dt = 1.0 / 30.0

    private func input(
        yaw: Double?,
        pitch: Double?,
        cameraYaw: Double?,
        cameraPitch: Double? = 0,
        rates: PoseRates = .zero,
        poseAge: TimeInterval = 0,
        angleAge: TimeInterval = 0
    ) -> GimbalController.Input {
        GimbalController.Input(
            pose: yaw.map { PoseSample(timestamp: 100, yawDeg: $0, pitchDeg: pitch ?? 0) },
            rates: rates,
            poseAge: poseAge,
            cameraYaw: cameraYaw,
            cameraPitch: cameraPitch,
            cameraAngleAge: angleAge,
            dt: dt
        )
    }

    /// 手不动、云台已在对的位置 → 不发指令
    func testAlignedPoseProducesStop() {
        let controller = GimbalController()
        let output = controller.step(input(yaw: 0, pitch: 0, cameraYaw: 0))
        XCTAssertEqual(output, .stick(.stopped))
    }

    /// 误差只在死区里 → 也不动
    func testDeadbandSuppressesMicroError() {
        let controller = GimbalController()
        let output = controller.step(input(yaw: 0.4, pitch: 0.3, cameraYaw: 0))
        XCTAssertEqual(output, .stick(.stopped))
    }

    /// 往右转 20° → 正向摇杆，并按斜率限制逐步爬升
    func testRightTurnProducesPositivePanRamp() {
        var controller = GimbalController()
        var firstCommand = GimbalCommand.stopped
        var lastCommand = GimbalCommand.stopped
        for step in 0..<12 {
            if case .stick(let command) = controller.step(input(yaw: 20, pitch: 0, cameraYaw: 0)) {
                if step == 0 { firstCommand = command }
                lastCommand = command
            }
        }
        XCTAssertGreaterThan(firstCommand.horizontal, 0)
        XCTAssertLessThanOrEqual(firstCommand.horizontal, 8)   // 240 units/s ÷ 30 Hz
        XCTAssertEqual(lastCommand.horizontal, 60)             // 饱和到协议上限
        XCTAssertEqual(lastCommand.vertical, 0)
    }

    /// 角度读数过期 → 立刻发停止，不能拿旧值继续闭环保
    func testStaleAngleStopsImmediately() {
        var controller = GimbalController()
        _ = controller.step(input(yaw: 20, pitch: 0, cameraYaw: 0))
        let output = controller.step(input(yaw: 20, pitch: 0, cameraYaw: 0, angleAge: 0.5))
        XCTAssertEqual(output, .stick(.stopped))
    }

    /// 姿态过期 → 斜坡回零
    func testStalePoseRampsDown() {
        var controller = GimbalController()
        for _ in 0..<12 { _ = controller.step(input(yaw: 20, pitch: 0, cameraYaw: 0)) }

        var last = GimbalCommand.stopped
        for _ in 0..<10 {
            if case .stick(let command) = controller.step(
                input(yaw: nil, pitch: nil, cameraYaw: 0, poseAge: 1.0)
            ) {
                last = command
            }
        }
        XCTAssertEqual(last, .stopped)
    }

    /// 快到 yaw 硬停止缺口时，禁止继续往缺口方向推
    func testLimitGuardBlocksIntoYawGap() {
        var controller = GimbalController()
        var output: ControllerOutput = .idle
        for _ in 0..<5 {
            output = controller.step(input(yaw: -75, pitch: 0, cameraYaw: -56.5))
        }
        XCTAssertEqual(output, .stick(.stopped))
    }

    /// 绝对模式：目标被夹进可达范围，重复目标不再发
    func testAbsoluteModeClampsAndDeduplicates() {
        var configuration = ControllerConfiguration()
        configuration.mode = .absolute
        let controller = GimbalController(configuration: configuration)

        let first = controller.step(input(yaw: 200, pitch: -70, cameraYaw: nil))
        guard case .angle(let yaw, let pitch) = first else {
            return XCTFail("期望绝对角度输出，实际 \(first)")
        }
        XCTAssertEqual(yaw, -160, accuracy: 0.001)
        XCTAssertEqual(pitch, LunaReach.pitchMinDeg, accuracy: 0.001)

        let second = controller.step(input(yaw: 200, pitch: -70, cameraYaw: nil))
        XCTAssertEqual(second, .idle)
    }

    /// 速度闭环里角速度前馈要真的起作用
    func testRateFeedForwardAddsToCommand() {
        var configuration = ControllerConfiguration()
        configuration.maxUnitsPerSecond = 10_000   // 本用例只比静态与动态的差值，先放开斜率限制
        var controller = GimbalController(configuration: configuration)
        let staticOutput = controller.step(input(yaw: 6, pitch: 0, cameraYaw: 0))
        controller.reset()
        let movingOutput = controller.step(
            input(yaw: 6, pitch: 0, cameraYaw: 0, rates: PoseRates(yawDegPerSecond: 40))
        )
        guard case .stick(let staticCommand) = staticOutput,
              case .stick(let movingCommand) = movingOutput else {
            return XCTFail("期望摇杆输出")
        }
        XCTAssertGreaterThan(movingCommand.horizontal, staticCommand.horizontal)
    }
}

final class PoseTests: XCTestCase {
    /// 30 deg/s 的匀速转头，滑窗估算应当基本对上
    func testKinematicsEstimatesConstantRate() {
        var kinematics = PoseKinematics()
        let start = 100.0
        for i in 0...18 {
            let t = start + Double(i) / 60.0
            kinematics.push(PoseSample(timestamp: t, yawDeg: 30 * (t - start), pitchDeg: 0))
        }
        let rates = kinematics.rates(at: start + 18.0 / 60.0)
        XCTAssertEqual(rates.yawDegPerSecond, 30, accuracy: 1.0)
        XCTAssertEqual(rates.pitchDegPerSecond, 0, accuracy: 0.5)
    }

    /// 校准后归零，转动后角度与转动量一致
    func testMapperCalibration() {
        var mapper = AttitudeMapper()
        let forward = Quaternion.identity             // 设备背面朝 -Z
        mapper.calibrate(forward)
        var mapped = mapper.mapped(forward)
        XCTAssertEqual(mapped.yaw, 0, accuracy: 0.001)
        XCTAssertEqual(mapped.pitch, 0, accuracy: 0.001)

        // 绕 Y 轴转 -30°（右手系）：手机朝右偏，yaw 应为 +30°
        let half = (-30.0 / 2) * Double.pi / 180
        let turned = Quaternion(x: 0, y: sin(half), z: 0, w: cos(half))
        mapped = mapper.mapped(turned)
        XCTAssertEqual(mapped.yaw, 30, accuracy: 0.001)
    }

    /// 抬起来 20°：pitch 应为 +20°
    func testMapperPitchUp() {
        var mapper = AttitudeMapper()
        mapper.calibrate(.identity)
        let half = (20.0 / 2) * Double.pi / 180
        let tilted = Quaternion(x: sin(half), y: 0, z: 0, w: cos(half))
        XCTAssertEqual(mapper.mapped(tilted).pitch, 20, accuracy: 0.001)
    }
}
