import Foundation

/// 极简 protobuf 读写：只覆盖 Luna 控制链路用到的 varint / sint32 / float / 嵌套消息。
/// 不做通用 schema 校验，够 cmd 226 与 cmd 39/86 的正文用即可。
public struct ByteWriter {
    public private(set) var bytes: [UInt8] = []

    public init() {}

    public mutating func append(_ byte: UInt8) { bytes.append(byte) }
    public mutating func append(_ more: [UInt8]) { bytes.append(contentsOf: more) }

    public mutating func appendUInt16LE(_ value: UInt16) {
        bytes.append(UInt8(value & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
    }

    public mutating func appendUInt32LE(_ value: UInt32) {
        bytes.append(UInt8(value & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
        bytes.append(UInt8((value >> 16) & 0xFF))
        bytes.append(UInt8((value >> 24) & 0xFF))
    }
}

public enum ProtoWireType: UInt64 {
    case varint = 0
    case fixed64 = 1
    case lengthDelimited = 2
    case fixed32 = 5
}

public struct ProtoWriter {
    public private(set) var bytes: [UInt8] = []

    public init() {}

    public mutating func varint(_ value: UInt64) {
        var v = value
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            bytes.append(byte)
        } while v != 0
    }

    public mutating func tag(_ field: Int, _ wire: ProtoWireType) {
        varint((UInt64(field) << 3) | wire.rawValue)
    }

    /// proto3 默认省略零值，Luna 的 SET_ANGLE 也按这个规则编码（roll=0 不上线）。
    public mutating func varintField(_ field: Int, _ value: UInt64) {
        guard value != 0 else { return }
        tag(field, .varint)
        varint(value)
    }

    /// sint32：zigzag 后再按 varint 编码。
    public mutating func sint32Field(_ field: Int, _ value: Int32) {
        guard value != 0 else { return }
        tag(field, .varint)
        let zigzag = (UInt32(bitPattern: value) << 1) ^ UInt32(bitPattern: value >> 31)
        varint(UInt64(zigzag))
    }

    public mutating func floatField(_ field: Int, _ value: Float) {
        guard value != 0 else { return }
        tag(field, .fixed32)
        appendFloatBits(value)
    }

    public mutating func boolField(_ field: Int, _ value: Bool) {
        guard value else { return }
        tag(field, .varint)
        varint(1)
    }

    public mutating func messageField(_ field: Int, _ writer: ProtoWriter) {
        tag(field, .lengthDelimited)
        varint(UInt64(writer.bytes.count))
        bytes.append(contentsOf: writer.bytes)
    }

    public mutating func appendFloatBits(_ value: Float) {
        let bits = value.bitPattern
        bytes.append(UInt8(bits & 0xFF))
        bytes.append(UInt8((bits >> 8) & 0xFF))
        bytes.append(UInt8((bits >> 16) & 0xFF))
        bytes.append(UInt8((bits >> 24) & 0xFF))
    }
}

public enum ProtoValue: Equatable {
    case varint(UInt64)
    case fixed32(UInt32)
    case fixed64(UInt64)
    case bytes([UInt8])

    public var asInt: Int? {
        switch self {
        case .varint(let v): return Int(v)
        case .fixed32(let v): return Int(v)
        default: return nil
        }
    }

    public var asFloat: Float? {
        switch self {
        case .fixed32(let v): return Float(bitPattern: v)
        default: return nil
        }
    }
}

public struct ProtoReader {
    private let bytes: [UInt8]
    private var offset: Int

    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
        self.offset = 0
    }

    public var isAtEnd: Bool { offset >= bytes.count }

    public mutating func next() -> (field: Int, value: ProtoValue)? {
        guard let key = readVarint() else { return nil }
        let field = Int(key >> 3)
        guard let wire = ProtoWireType(rawValue: key & 0x07) else { return nil }

        switch wire {
        case .varint:
            guard let v = readVarint() else { return nil }
            return (field, .varint(v))
        case .fixed32:
            guard offset + 4 <= bytes.count else { return nil }
            let v = UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
            offset += 4
            return (field, .fixed32(v))
        case .fixed64:
            guard offset + 8 <= bytes.count else { return nil }
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(bytes[offset + i]) << (8 * UInt64(i)) }
            offset += 8
            return (field, .fixed64(v))
        case .lengthDelimited:
            guard let len = readVarint(), offset + Int(len) <= bytes.count else { return nil }
            let slice = Array(bytes[offset..<(offset + Int(len))])
            offset += Int(len)
            return (field, .bytes(slice))
        }
    }

    private mutating func readVarint() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }
}
