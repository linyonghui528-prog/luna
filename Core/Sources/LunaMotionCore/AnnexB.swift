import Foundation

/// 图传编码。Luna 的预览在有的固件上是 H.264，有的固件上是 HEVC，
/// 所以两种都要能认，不能写死。
public enum VideoCodec: String, Sendable {
    case avc
    case hevc

    public var title: String {
        switch self {
        case .avc: return "H.264"
        case .hevc: return "H.265"
        }
    }
}

/// 一个可解码的访问单元（一帧图）。
public struct VideoAccessUnit: Sendable {
    /// 去掉参数集之后的 NAL 列表（VCL + SEI 等）。
    public let nals: [[UInt8]]
    /// 当前生效的参数集，按解码器要求的顺序：AVC 是 SPS/PPS，HEVC 是 VPS/SPS/PPS。
    public let parameterSets: [[UInt8]]
    public let codec: VideoCodec
    public let isKeyFrame: Bool

    /// 4 字节大端长度前缀的形式（AVCC），给 `CMSampleBuffer` 用。
    public var avcc: [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(nals.reduce(0) { $0 + $1.count + 4 })
        for nal in nals {
            let n = UInt32(nal.count)
            out.append(UInt8((n >> 24) & 0xFF))
            out.append(UInt8((n >> 16) & 0xFF))
            out.append(UInt8((n >> 8) & 0xFF))
            out.append(UInt8(n & 0xFF))
            out.append(contentsOf: nal)
        }
        return out
    }
}

/// Annex-B 码流组装器：把图传帧里一串 `00 00 00 01` 分隔的 NAL 拼成可解码的帧。
///
/// 行为对齐社区实机实现：图传媒体包是 **NAL 对齐** 的，所以每个包末尾那段没有后继
/// 起始码的 NAL 直接当完整 NAL 收下（否则最后一帧要等下一个包才出，白加一包延迟）。
/// 代价是万一某个包真把 NAL 切断了，会拼出一个坏帧——解码器会跳到下一个 IDR 恢复，
/// 对监视器来说可以接受。
public struct AnnexBAssembler {
    public private(set) var codec: VideoCodec?
    public private(set) var parameterSets: [Int: [UInt8]] = [:]

    private var buffer: [UInt8] = []
    private var undecided: [[UInt8]] = []
    private var pending: [[UInt8]] = []
    private var pendingHasPicture = false
    private var pendingIsKey = false

    public init() {}

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        undecided.removeAll()
        pending.removeAll()
        pendingHasPicture = false
        pendingIsKey = false
        parameterSets.removeAll()
        codec = nil
    }

    /// 喂一个媒体包（已经剥掉 9 字节内层头），返回这次凑齐的帧。
    public mutating func appendPacket(_ chunk: [UInt8]) -> [VideoAccessUnit] {
        if !chunk.isEmpty { buffer.append(contentsOf: chunk) }
        let starts = Self.startCodes(buffer)
        if starts.isEmpty {
            // 一直没有起始码：别让缓冲无限长（正常的包不会走到这里）
            if buffer.count > 4 * 1024 * 1024 { buffer.removeAll(keepingCapacity: true) }
            return []
        }

        var produced: [VideoAccessUnit] = []
        if starts.count >= 2 {
            for index in 0..<(starts.count - 1) {
                let from = starts[index].offset + starts[index].length
                let to = starts[index + 1].offset
                if to > from {
                    consume(Array(buffer[from..<to]), into: &produced)
                }
            }
            buffer.removeFirst(starts[starts.count - 1].offset)
        }

        // 只剩一个起始码、后面有内容：按"包即 NAL"处理，直接收下
        let tail = Self.startCodes(buffer)
        if tail.count == 1, buffer.count > tail[0].offset + tail[0].length {
            consume(Array(buffer[(tail[0].offset + tail[0].length)...]), into: &produced)
            buffer.removeAll(keepingCapacity: true)
        }
        flush(into: &produced)
        return produced
    }

    // MARK: - NAL 归类

    private mutating func consume(_ nal: [UInt8], into produced: inout [VideoAccessUnit]) {
        guard !nal.isEmpty else { return }

        guard let selected = codec else {
            undecided.append(nal)
            guard let detected = Self.detect(nal) else { return }
            codec = detected
            let buffered = undecided
            undecided.removeAll()
            for item in buffered { consumeKnown(item, codec: detected, into: &produced) }
            return
        }
        consumeKnown(nal, codec: selected, into: &produced)
    }

    private mutating func consumeKnown(_ nal: [UInt8], codec selected: VideoCodec, into produced: inout [VideoAccessUnit]) {
        let type = Self.type(of: nal, codec: selected)
        let isPicture = selected == .avc ? (type == 1 || type == 5) : (0...31).contains(type)
        let headerSize = selected == .hevc ? 2 : 1
        // first_mb_in_slice / first_slice_segment_in_pic_flag 置位 = 新一帧开始
        let startsPicture = isPicture && nal.count > headerSize && (nal[headerSize] & 0x80) != 0
        let leadsNextPicture = selected == .avc
            ? [6, 7, 8, 9].contains(type)
            : [32, 33, 34, 35, 39, 40].contains(type)

        if pendingHasPicture && (startsPicture || leadsNextPicture) {
            flush(into: &produced)
        }

        let isParameterSet = selected == .avc
            ? (type == 7 || type == 8)
            : (32...34).contains(type)

        if isParameterSet {
            if parameterSets[type] != nal { parameterSets[type] = nal }
        } else {
            pending.append(nal)
        }
        if isPicture { pendingHasPicture = true }
        if selected == .avc && type == 5 { pendingIsKey = true }
        if selected == .hevc && (16...23).contains(type) { pendingIsKey = true }
    }

    private mutating func flush(into produced: inout [VideoAccessUnit]) {
        guard pendingHasPicture, let currentCodec = codec else {
            pending.removeAll()
            pendingHasPicture = false
            pendingIsKey = false
            return
        }
        let sets = Self.orderedParameterSets(parameterSets, codec: currentCodec)
        produced.append(VideoAccessUnit(
            nals: pending,
            parameterSets: sets,
            codec: currentCodec,
            isKeyFrame: pendingIsKey
        ))
        pending.removeAll()
        pendingHasPicture = false
        pendingIsKey = false
    }

    // MARK: - 字节层

    static func orderedParameterSets(_ sets: [Int: [UInt8]], codec: VideoCodec) -> [[UInt8]] {
        switch codec {
        case .avc:
            return [sets[7], sets[8]].compactMap { $0 }
        case .hevc:
            return [sets[32], sets[33], sets[34]].compactMap { $0 }
        }
    }

    static func detect(_ nal: [UInt8]) -> VideoCodec? {
        guard let first = nal.first, first & 0x80 == 0 else { return nil }
        let hevcType = Int((first >> 1) & 0x3F)
        // Luna 的 HEVC 预览用 layer 0，头字节最低位为 0；不判这一位会把 H.264 的
        // 0x41 普通片误认成 VPS(32)。
        if (32...34).contains(hevcType), first & 0x01 == 0, nal.count > 1 { return .hevc }
        let avcType = Int(first & 0x1F)
        if avcType == 7 || avcType == 8 { return .avc }
        return nil
    }

    static func type(of nal: [UInt8], codec: VideoCodec) -> Int {
        guard let first = nal.first else { return -1 }
        return codec == .avc ? Int(first & 0x1F) : Int((first >> 1) & 0x3F)
    }

    static func startCodes(_ data: [UInt8]) -> [(offset: Int, length: Int)] {
        var result: [(offset: Int, length: Int)] = []
        var i = 0
        while i + 3 < data.count {
            if data[i] == 0 && data[i + 1] == 0 {
                if data[i + 2] == 1 {
                    result.append((i, 3))
                    i += 3
                    continue
                }
                if data[i + 2] == 0 && data[i + 3] == 1 {
                    result.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        return result
    }
}

/// 一帧图的可读统计，界面上显示用。
public struct LiveStats: Equatable, Sendable {
    public var width: Int = 0
    public var height: Int = 0
    public var codec: VideoCodec?
    public var frames: Int = 0
    public var keyFrames: Int = 0
    public var bytes: Int = 0

    public init() {}

    public var resolutionText: String {
        width > 0 && height > 0 ? "\(width)×\(height)" : "—"
    }

    /// 按 kb/s 显示，图传带宽能直接看出卡不卡。
    public func bitrateText(over seconds: Double) -> String {
        guard seconds > 0.2 else { return "—" }
        return String(format: "%.1f Mb/s", Double(bytes) * 8 / seconds / 1_000_000)
    }
}
