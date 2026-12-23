import XCTest
@testable import LunaMotionCore

final class LunaCommandTests: XCTestCase {
    /// 手工编码示例（社区文档）：SET_ANGLE pitch 10.0 / yaw 30.0
    func testSetAngleMatchesDocumentedBytes() {
        let body = LunaGimbalBody.setAngle(roll: 0, pitch: 10, yaw: 30)
        XCTAssertEqual(Data(body), Data(hex: "08 05 2a 0a 15 00 00 20 41 1d 00 00 f0 41"))
    }

    func testSetAngleOmitsZeroRoll() {
        let body = LunaGimbalBody.setAngle(roll: 0, pitch: 0, yaw: 5)
        XCTAssertEqual(Data(body), Data(hex: "08 05 2a 05 1d 00 00 a0 40"))
    }

    /// 与 Luna-Ultra-Monitor 的 move() 逐字节一致
    func testMoveMatchesCommunityEncoding() {
        XCTAssertEqual(Data(LunaGimbalBody.move(horizontal: 12, vertical: 4)),
                       Data(hex: "08 01 12 04 08 08 10 18 20 04"))
        XCTAssertEqual(Data(LunaGimbalBody.move(horizontal: 0, vertical: 0)),
                       Data(hex: "08 01 12 00 20 04"))
    }

    func testMoveClampsToProtocolRange() {
        let clamped = LunaGimbalBody.move(horizontal: 999, vertical: -999)
        var reader = ProtoReader(clamped)
        XCTAssertEqual(reader.next()?.field, 1)
        guard case .bytes(let nested)? = reader.next()?.value else {
            return XCTFail("缺少 virtual_rc 子消息")
        }
        var inner = ProtoReader(nested)
        XCTAssertEqual(inner.next()?.value, .varint(119))   // zigzag(-60) = 119
        XCTAssertEqual(inner.next()?.value, .varint(120))   // zigzag(60) = 120
    }

    func testAngleActionBodies() {
        XCTAssertEqual(Data(LunaGimbalBody.getAngle), Data(hex: "08 06"))
        XCTAssertEqual(Data(LunaGimbalBody.backCenter), Data(hex: "08 02"))
        XCTAssertEqual(Data(LunaGimbalBody.flip), Data(hex: "08 03"))
        XCTAssertEqual(Data(LunaBody.wakeGimbal), Data(hex: "08 05"))
    }

    func testParseGimbalResponse() {
        // 回复是 GimbalControlResp { grf=1; roll=2; pitch=3; yaw=4 }：
        // pitch 10.0 = 0x41200000（field 3, fixed32 → 1d），yaw 30.0 = 0x41f00000（field 4 → 25）
        let body: [UInt8] = [0x1D, 0x00, 0x00, 0x20, 0x41, 0x25, 0x00, 0x00, 0xF0, 0x41]
        let readback = LunaParser.gimbalResponse(body)
        XCTAssertEqual(readback?.resultFlag, 0)
        XCTAssertEqual(readback?.pitch ?? -1, 10, accuracy: 0.001)
        XCTAssertEqual(readback?.yaw ?? -1, 30, accuracy: 0.001)

        XCTAssertEqual(LunaParser.gimbalResponse([0x08, 0x01])?.resultFlag, 1)

        // 带 roll 与 grf 的完整回复：grf=1, roll=-5, pitch=0（零值省略）, yaw=-20
        let full: [UInt8] = [
            0x08, 0x01,
            0x15, 0x00, 0x00, 0xA0, 0xC0,
            0x1D, 0x00, 0x00, 0x00, 0x00,
            0x25, 0x00, 0x00, 0xA0, 0xC1,
        ]
        let fullReadback = LunaParser.gimbalResponse(full)
        XCTAssertEqual(fullReadback?.resultFlag, 1)
        XCTAssertEqual(fullReadback?.roll ?? 0, -5, accuracy: 0.001)
        XCTAssertEqual(fullReadback?.yaw ?? 0, -20, accuracy: 0.001)
    }

    func testAuthorizationStatus() {
        XCTAssertEqual(LunaParser.authorizationStatus([0x08, 0x00]), 0)
        XCTAssertEqual(LunaParser.authorizationStatus([0x08, 0x01]), 1)
        XCTAssertNil(LunaParser.authorizationStatus([]))
    }

    // MARK: - 录制

    /// StartCapture 用 field 1，StopCapture 用 field 2 —— 这点写反了相机会直接拒绝。
    func testCaptureBodies() {
        XCTAssertEqual(Data(LunaCaptureBody.start()), Data(hex: "08 01"))
        XCTAssertEqual(Data(LunaCaptureBody.stop()), Data(hex: "10 01"))
        XCTAssertEqual(Data(LunaCaptureBody.start(mode: .slowMotion)), Data(hex: "08 09"))
        XCTAssertEqual(Data(LunaCaptureBody.stop(mode: .pureVideo)), Data(hex: "10 0b"))
    }

    /// cmd 15 的回复把 CameraCaptureStatus 套在 field 1 里；通知 8208 是裸的。
    func testParseCaptureStatusNestedAndBare() {
        // 内层：state=1、seconds=42
        let inner: [UInt8] = [0x08, 0x01, 0x10, 0x2A]
        // 外层：field 1 长度 4 + 内层
        let nested: [UInt8] = [0x0A, 0x04] + inner

        let fromReply = LunaParser.captureStatus(nested, nested: true)
        XCTAssertEqual(fromReply?.state, 1)
        XCTAssertEqual(fromReply?.seconds, 42)
        XCTAssertEqual(fromReply?.isRecording, true)
        XCTAssertEqual(fromReply?.elapsedText, "00:42")

        let fromNotification = LunaParser.captureStatus(inner, nested: false)
        XCTAssertEqual(fromNotification?.state, 1)
        XCTAssertEqual(fromNotification?.seconds, 42)

        // 当成裸的解析嵌套帧，只能读到一条没意义的 field 1
        XCTAssertNotEqual(LunaParser.captureStatus(nested, nested: false)?.state, 1)
    }

    func testCaptureStatusIdleAndFormatting() {
        let idle = LunaParser.captureStatus([0x0A, 0x02, 0x08, 0x00], nested: true)
        XCTAssertEqual(idle?.title, "待机")
        XCTAssertFalse(idle?.isRecording ?? true)
        // 相机在待机时不报秒数，所以没有计时文本，而不是 00:00
        XCTAssertNil(idle?.elapsedText)

        XCTAssertEqual(CaptureStatus(state: 1, seconds: 65).elapsedText, "01:05")
        XCTAssertEqual(CaptureStatus(state: 1, seconds: 3725).elapsedText, "1:02:05")
        XCTAssertNil(CaptureStatus(state: 1).elapsedText)
        XCTAssertEqual(CaptureStatus(state: 4).title, "拍照中")

        // 8 是改设置时的过渡态，不能当成"在录制"，否则调完参数按钮就错位成"停止录制"
        XCTAssertFalse(CaptureStatus(state: 8).isRecording)
        XCTAssertEqual(CaptureStatus(state: 8).title, "设置同步中")
        XCTAssertTrue(CaptureStatus(state: 1).isRecording)
    }
}

final class ReachTests: XCTestCase {
    func testPitchClamp() {
        XCTAssertEqual(LunaReach.clampPitch(-70), LunaReach.pitchMinDeg)
        XCTAssertEqual(LunaReach.clampPitch(120), LunaReach.pitchMaxDeg)
        XCTAssertEqual(LunaReach.clampPitch(20), 20)
    }

    func testYawGapIsUnreachable() {
        XCTAssertFalse(LunaReach.isYawReachable(-90))
        XCTAssertTrue(LunaReach.isYawReachable(0))
        XCTAssertTrue(LunaReach.isYawReachable(179))
        XCTAssertTrue(LunaReach.isYawReachable(-160))
    }

    func testClampYawSnapsToNearestEdge() {
        // 缺口 -125.4…-58.5，两侧各留 1 度余量
        XCTAssertEqual(LunaReach.clampYaw(-120), LunaReach.yawGapMinDeg - 1, accuracy: 0.001)
        XCTAssertEqual(LunaReach.clampYaw(-60), LunaReach.yawGapMaxDeg + 1, accuracy: 0.001)
    }

    func testWrapKeepsSetInFirmwareRange() {
        XCTAssertEqual(LunaReach.wrapYaw(200), -160, accuracy: 0.001)
        XCTAssertEqual(LunaReach.wrapYaw(-200), 160, accuracy: 0.001)
        // 170 → -170 走最短弧跨 ±180，落点仍是 -170
        XCTAssertEqual(LunaReach.shortestArcTarget(from: 170, to: -170), -170, accuracy: 0.001)
    }
}
