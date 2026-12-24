import Foundation

/// UCD2 分帧（影石 Luna Ultra 相机控制协议）。
///
/// 线上布局：
/// ```
/// "UCD2" | ver=1 | hdrLen=12 | type | seq | payloadLen:u32le | payload | checksum:u32le
/// ```
/// 校验和不是标准 CRC-32：初值 `0xFFFFFFFF`，每字节先 XOR 进低字节，
/// 再做 4 轮 MSB-first 表驱动（多项式 `0x04C11DB7`），无最终异或。
public enum UCD2 {
    public static let magic: [UInt8] = [0x55, 0x43, 0x44, 0x32]  // "UCD2"
    public static let version: UInt8 = 1
    public static let plainHeaderLength: UInt8 = 12

    public enum Kind: UInt8 {
        case media = 1       // 图传/媒体
        case message = 4     // 命令与回复
        case heartbeat = 5   // 心跳 / 握手 greeting
    }

    /// 30 位 request ID 之外的标志位，请求和回复都会置上。
    public static let identifierFlag: UInt32 = 0x8000_0000
    public static let identifierMask: UInt32 = 0x3FFF_FFFF

    static let checksumTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index) << 24
        for _ in 0..<8 {
            value = (value & 0x8000_0000) != 0
                ? (value << 1) ^ 0x04C1_1DB7
                : (value << 1)
        }
        return value
    }

    public static func checksum(_ bytes: [UInt8]) -> UInt32 {
        checksum(bytes[...])
    }

    public static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var value: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            value ^= UInt32(byte)
            for _ in 0..<4 {
                value = (value << 8) ^ checksumTable[Int(value >> 24)]
            }
        }
        return value
    }

    /// 日志/诊断用的十六进制。`limit` 只截显示长度，尾巴上会标明总长。
    public static func hex(_ bytes: [UInt8], limit: Int = 32) -> String {
        let head = bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
        return bytes.count > limit ? "\(head) …(共 \(bytes.count) 字节)" : head
    }
}

// MARK: - 编码

public enum UCD2Encoder {
    public static func frame(kind: UCD2.Kind, sequence: UInt8, payload: [UInt8]) -> [UInt8] {
        var out = UCD2.magic
        out.append(UCD2.version)
        out.append(UCD2.plainHeaderLength)
        out.append(kind.rawValue)
        out.append(sequence)
        out.append(contentsOf: littleEndian(UInt32(payload.count)))
        out.append(contentsOf: payload)
        out.append(contentsOf: littleEndian(UCD2.checksum(out)))
        return out
    }

    /// type=4 消息：9 字节内层头（code / content type / identifier / reserved）加正文。
    public static func message(
        sequence: UInt8,
        code: UInt16,
        body: [UInt8],
        requestID: UInt32,
        contentType: UInt8 = 2
    ) -> [UInt8] {
        var payload: [UInt8] = []
        payload.append(UInt8(code & 0xFF))
        payload.append(UInt8((code >> 8) & 0xFF))
        payload.append(contentType)
        payload.append(contentsOf: littleEndian(UCD2.identifierFlag | (requestID & UCD2.identifierMask)))
        payload.append(0x00)
        payload.append(0x00)
        payload.append(contentsOf: body)
        return frame(kind: .message, sequence: sequence, payload: payload)
    }

    /// 空 type=5 心跳；相机侧 1 Hz 自发，客户端建议 2 s 一次。
    public static func heartbeat(sequence: UInt8) -> [UInt8] {
        frame(kind: .heartbeat, sequence: sequence, payload: [])
    }

    public static var tcpPreface: [UInt8] {
        [0x11, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00,
         0xAF, 0xFA, 0xAF, 0xFA, 0xAF, 0xFA, 0xAF, 0xFA, 0xAF, 0xFA]
    }

    static func littleEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF),
         UInt8((value >> 8) & 0xFF),
         UInt8((value >> 16) & 0xFF),
         UInt8((value >> 24) & 0xFF)]
    }
}

// MARK: - 解码

public struct UCD2Frame {
    public let kind: UCD2.Kind
    public let sequence: UInt8
    public let payload: [UInt8]

    public init(kind: UCD2.Kind, sequence: UInt8, payload: [UInt8]) {
        self.kind = kind
        self.sequence = sequence
        self.payload = payload
    }
}

public struct UCD2Message {
    public let code: UInt16
    public let contentType: UInt8
    public let requestID: UInt32
    public let body: [UInt8]

    public var isSuccess: Bool { code == 200 }
    public var isRejected: Bool { code == 500 }
    public var isNotification: Bool { code >= 8192 }

    public init?(frame: UCD2Frame) {
        guard frame.kind == .message, frame.payload.count >= 9 else { return nil }
        let p = frame.payload
        code = UInt16(p[0]) | (UInt16(p[1]) << 8)
        contentType = p[2]
        let identifier = UInt32(p[3]) | (UInt32(p[4]) << 8) | (UInt32(p[5]) << 16) | (UInt32(p[6]) << 24)
        requestID = identifier & UCD2.identifierMask
        body = Array(p[9...])
    }
}

/// 单个有序字节流的分帧器：容忍任意切分与粘包，坏帧跳过并计数。
public struct UCD2Reassembler {
    public private(set) var badChecksums = 0
    public private(set) var rejectedHeaders = 0
    public var maxFrameSize: Int
    private var pending: [UInt8] = []

    public init(maxFrameSize: Int = 4 * 1024 * 1024) {
        self.maxFrameSize = maxFrameSize
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: true)
        badChecksums = 0
        rejectedHeaders = 0
    }

    public mutating func append(_ chunk: [UInt8]) -> [UCD2Frame] {
        pending.append(contentsOf: chunk)
        var frames: [UCD2Frame] = []

        while pending.count >= 4 {
            guard let start = indexOfMagic() else {
                pending.removeLast(min(3, pending.count))
                break
            }
            if start > 0 { pending.removeFirst(start) }
            if pending.count < 12 { break }

            let headerLength = Int(pending[5])
            let payloadLength = Int(pending[8])
                | (Int(pending[9]) << 8)
                | (Int(pending[10]) << 16)
                | (Int(pending[11]) << 24)
            let total = headerLength + payloadLength + 4
            guard pending[4] == UCD2.version,
                  headerLength >= Int(UCD2.plainHeaderLength),
                  payloadLength >= 0,
                  total <= maxFrameSize
            else {
                rejectedHeaders += 1
                pending.removeFirst(1)
                continue
            }
            if pending.count < total { break }

            let raw = Array(pending[0..<total])
            let expected = UInt32(raw[total - 4])
                | (UInt32(raw[total - 3]) << 8)
                | (UInt32(raw[total - 2]) << 16)
                | (UInt32(raw[total - 1]) << 24)
            guard UCD2.checksum(raw[0..<(total - 4)]) == expected else {
                badChecksums += 1
                pending.removeFirst(1)
                continue
            }

            if let kind = UCD2.Kind(rawValue: raw[6]) {
                let payload = Array(raw[headerLength..<(headerLength + payloadLength)])
                frames.append(UCD2Frame(kind: kind, sequence: raw[7], payload: payload))
            }
            pending.removeFirst(total)
        }
        return frames
    }

    private func indexOfMagic() -> Int? {
        guard pending.count >= 4 else { return nil }
        for i in 0...(pending.count - 4) where pending[i] == 0x55
            && pending[i + 1] == 0x43
            && pending[i + 2] == 0x44
            && pending[i + 3] == 0x32 {
            return i
        }
        return nil
    }
}
