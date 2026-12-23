import XCTest
@testable import LunaMotionCore

/// 夹具来自真实抓包（OpenInstaCine 的离线抓包帧），
/// 这些断言等价于 `tools/verify_protocol.py` 里已经跑通的那 11 项。
final class UCD2FrameTests: XCTestCase {
    /// 真实的 GET_OPTIONS 帧：seq=0x10、code=8、requestID=1、正文 08 30 08 0f 08 0b
    private let getOptions = Data(hex:
        "55 43 44 32 01 0c 04 10 0f 00 00 00 "
        + "08 00 02 01 00 00 80 00 00 08 30 08 0f 08 0b 7c 00 8e 7c")

    private let lunaGreeting = Data(hex: "55 43 44 32 01 0c 05 01 00 00 00 00 11 28 34 b2")

    private let lunaLiveStart = Data(hex:
        "55 43 44 32 01 0c 04 52 15 00 00 00 01 00 02 4d 00 00 80 00 00 "
        + "10 01 20 80 f7 02 38 2b 50 0e 60 01 e4 97 c1 ce")

    func testChecksumMatchesCapturedFrame() {
        let bytes = [UInt8](getOptions)
        let body = Array(bytes[0..<(bytes.count - 4)])
        let tail = bytes.suffix(4)
        let captured = UInt32(tail[tail.startIndex])
            | (UInt32(tail[tail.startIndex + 1]) << 8)
            | (UInt32(tail[tail.startIndex + 2]) << 16)
            | (UInt32(tail[tail.startIndex + 3]) << 24)
        XCTAssertEqual(UCD2.checksum(body), captured)
    }

    func testChecksumRegressionOnLongStream() {
        var bytes: [UInt8] = []
        for _ in 0..<256 { bytes.append(contentsOf: (0...255).map(UInt8.init)) }
        XCTAssertEqual(UCD2.checksum(bytes), 0x582A_0F28)
    }

    func testRebuiltGetOptionsFrameIsByteIdentical() {
        let rebuilt = UCD2Encoder.message(
            sequence: 0x10,
            code: 8,
            body: [0x08, 0x30, 0x08, 0x0F, 0x08, 0x0B],
            requestID: 1
        )
        XCTAssertEqual(Data(rebuilt), getOptions)
    }

    func testGreetingAndLiveStartReassemble() {
        var reassembler = UCD2Reassembler()
        let frames = reassembler.append([UInt8](lunaGreeting + lunaLiveStart))
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].kind, .heartbeat)
        XCTAssertEqual(frames[1].kind, .message)

        let message = UCD2Message(frame: frames[1])
        XCTAssertEqual(message?.code, 1)
        XCTAssertEqual(message?.requestID, 77)
        XCTAssertEqual(message.map { Data($0.body) } ?? Data(),
                       Data(hex: "10 01 20 80 f7 02 38 2b 50 0e 60 01"))
    }

    func testEverySplitPointRecovers() {
        let bytes = [UInt8](getOptions)
        for split in 1..<bytes.count {
            var reassembler = UCD2Reassembler()
            XCTAssertTrue(reassembler.append(Array(bytes[0..<split])).isEmpty)
            let frames = reassembler.append(Array(bytes[split...]) + bytes)
            XCTAssertEqual(frames.count, 2, "split at \(split)")
        }
    }

    func testCorruptedFrameIsSkippedAndRecovered() {
        var corrupted = [UInt8](getOptions)
        corrupted[21] ^= 0x01
        var reassembler = UCD2Reassembler()
        let frames = reassembler.append([0x6E, 0x6F] + corrupted + [UInt8](getOptions))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(reassembler.badChecksums, 1)
    }
}

// MARK: - 小工具

extension Data {
    init(hex: String) {
        let cleaned = hex.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
        var bytes: [UInt8] = []
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            if let byte = UInt8(cleaned[index..<next], radix: 16) { bytes.append(byte) }
            index = next
        }
        self.init(bytes)
    }
}
