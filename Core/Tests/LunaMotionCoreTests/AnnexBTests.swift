import XCTest
@testable import LunaMotionCore

final class AnnexBTests: XCTestCase {
    // 起始码 + 假 NAL：[00 00 00 01] 头字节 内容
    private func nal(_ header: UInt8, _ payload: [UInt8] = [0x00]) -> [UInt8] {
        [0x00, 0x00, 0x00, 0x01, header] + payload
    }

    // MARK: - 图传启动命令

    func testStartLiveBodies() {
        XCTAssertEqual(
            LunaLiveBody.startPrimary,
            [0x10, 0x01, 0x20, 0x80, 0xF7, 0x02, 0x38, 0x2B, 0x50, 0x0E, 0x60, 0x01]
        )
        XCTAssertEqual(
            LunaLiveBody.startFallback,
            [0x10, 0x01, 0x30, 0x28, 0x38, 0x09, 0x40, 0x01, 0x48, 0x28, 0x50, 0x12]
        )
        XCTAssertTrue(LunaLiveBody.stop.isEmpty)
    }

    /// 开流前的准备命令：cmd 8 必须带字段，cmd 118 是拍摄视图 `{1:5}`
    func testLiveOpenSequenceBodies() {
        XCTAssertEqual(LunaOptionsBody.captureView, [0x08, 0x30, 0x08, 0x0F, 0x08, 0x0B])
        XCTAssertEqual(LunaBody.wakeGimbal, [0x08, 0x05])
    }

    func testHexTruncation() {
        XCTAssertEqual(UCD2.hex([0x00, 0x0A], limit: 4), "00 0a")
        XCTAssertEqual(UCD2.hex([0x01, 0x02, 0x03], limit: 2), "01 02 …(共 3 字节)")
    }

    // MARK: - 媒体帧内层头

    func testVideoChunkStripsHeader() {
        let annexB: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x65, 0xAA]
        let payload: [UInt8] = [0x20] + Array(repeating: 0x00, count: 8) + annexB
        XCTAssertEqual(LunaMedia.videoChunk(from: payload), annexB)

        // 其他子流（缩略图等）不当视频
        let other: [UInt8] = [0x21] + Array(repeating: 0x00, count: 8) + annexB
        XCTAssertNil(LunaMedia.videoChunk(from: other))
        // 只有内层头、没有码流
        XCTAssertNil(LunaMedia.videoChunk(from: [0x20] + Array(repeating: 0x00, count: 8)))
        XCTAssertNil(LunaMedia.videoChunk(from: [0x20, 0x00]))
    }

    // MARK: - H.264

    func testAVCParameterSetsAndKeyFrame() {
        var assembler = AnnexBAssembler()
        // SPS(7) + PPS(8) + IDR(5)
        var packet = nal(0x67, [0x42, 0x00, 0x1E])
        packet += nal(0x68, [0xCE, 0x3C])
        packet += nal(0x65, [0x88, 0x84, 0x00, 0x33])

        let units = assembler.appendPacket(packet)
        XCTAssertEqual(units.count, 1)
        guard let unit = units.first else { return }
        XCTAssertEqual(unit.codec, .avc)
        XCTAssertTrue(unit.isKeyFrame)
        XCTAssertEqual(unit.parameterSets.count, 2)
        XCTAssertEqual(unit.parameterSets[0].first, 0x67)
        XCTAssertEqual(unit.parameterSets[1].first, 0x68)
        // 参数集不进样本，样本里只有那一片 IDR
        XCTAssertEqual(unit.nals.count, 1)
        XCTAssertEqual(unit.nals[0].first, 0x65)
    }

    func testAVCNonKeyFrameAndTwoFrames() {
        var assembler = AnnexBAssembler()
        _ = assembler.appendPacket(nal(0x67) + nal(0x68) + nal(0x65, [0x88, 0x01]))

        // 一个包里两片普通 P 片（first_mb_in_slice 置位 = 各是一帧）
        let units = assembler.appendPacket(nal(0x41, [0x9A, 0x02]) + nal(0x41, [0x9A, 0x03]))
        XCTAssertEqual(units.count, 2)
        for unit in units {
            XCTAssertEqual(unit.codec, .avc)
            XCTAssertFalse(unit.isKeyFrame)
            XCTAssertEqual(unit.nals.count, 1)
            XCTAssertEqual(unit.nals[0].first, 0x41)
        }
    }

    func testAVCCLengthPrefix() {
        var assembler = AnnexBAssembler()
        let units = assembler.appendPacket(nal(0x67) + nal(0x68) + nal(0x65, [0x88, 0x84]))
        guard let unit = units.first else { return XCTFail("没出帧") }
        let avcc = unit.avcc
        // 4 字节大端长度 + NAL
        XCTAssertEqual(Array(avcc.prefix(4)), [0x00, 0x00, 0x00, 0x03])
        XCTAssertEqual(Array(avcc.dropFirst(4)), unit.nals[0])
        XCTAssertEqual(avcc.count, unit.nals[0].count + 4)
    }

    // MARK: - H.265

    func testHEVCDetectionAndParameterSets() {
        var assembler = AnnexBAssembler()
        // VPS(32): 0x40 0x01；SPS(33): 0x42 0x01；PPS(34): 0x44 0x01
        // IDR_W_RADL(19): 0x26 0x01，首片标志在第二字节最高位
        var packet = nal(0x40, [0x01, 0x0C])
        packet += nal(0x42, [0x01, 0x01])
        packet += nal(0x44, [0x01, 0xC0])
        packet += nal(0x26, [0x01, 0xAF, 0x08])

        let units = assembler.appendPacket(packet)
        XCTAssertEqual(units.count, 1)
        guard let unit = units.first else { return }
        XCTAssertEqual(unit.codec, .hevc)
        XCTAssertTrue(unit.isKeyFrame)
        XCTAssertEqual(unit.parameterSets.count, 3)
        XCTAssertEqual(unit.parameterSets.map { $0.first ?? 0 }, [0x40, 0x42, 0x44])
        XCTAssertEqual(unit.nals.count, 1)
        XCTAssertEqual(unit.nals[0].first, 0x26)
    }

    /// H.264 的普通片 0x41 不能被误判成 HEVC 的 VPS(32)
    func testAVCSliceNotMistakenForVPS() {
        var assembler = AnnexBAssembler()
        _ = assembler.appendPacket(nal(0x67) + nal(0x68) + nal(0x65, [0x88]))
        _ = assembler.appendPacket(nal(0x41, [0x9A]))
        XCTAssertEqual(assembler.codec, .avc)
    }

    // MARK: - 抖动与垃圾

    func testGarbageBeforeStreamIsIgnored() {
        var assembler = AnnexBAssembler()
        // 没有起始码的垃圾不应该产出帧
        XCTAssertTrue(assembler.appendPacket([0x12, 0x34, 0x56]).isEmpty)
        let units = assembler.appendPacket(nal(0x67) + nal(0x68) + nal(0x65, [0x88]))
        XCTAssertEqual(units.count, 1)
    }

    func testResetClearsCodecAndParameterSets() {
        var assembler = AnnexBAssembler()
        _ = assembler.appendPacket(nal(0x67) + nal(0x68) + nal(0x65, [0x88]))
        XCTAssertEqual(assembler.codec, .avc)
        assembler.reset()
        XCTAssertNil(assembler.codec)
        XCTAssertTrue(assembler.parameterSets.isEmpty)
    }

    // MARK: - 统计

    func testLiveStatsText() {
        var stats = LiveStats()
        XCTAssertEqual(stats.resolutionText, "—")
        stats.width = 1920
        stats.height = 1080
        XCTAssertEqual(stats.resolutionText, "1920×1080")
        stats.bytes = 3_000_000
        XCTAssertEqual(stats.bitrateText(over: 1), "24.0 Mb/s")
        XCTAssertEqual(stats.bitrateText(over: 0), "—")
    }
}
