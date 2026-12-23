import AVFoundation
import CoreMedia
import Foundation
import LunaMotionCore

/// 图传解码管线：Annex-B 片段 → 可解码的访问单元 → `CMSampleBuffer`。
///
/// 走"压缩样本直接交给 `AVSampleBufferDisplayLayer`"这条路：由系统去解 H.264/H.265，
/// 自己不用写 `VTDecompressionSession` 回调，少一层出错的地方。
/// 所有方法都在串行队列上跑，`ingest` 由链路队列直接调用。
final class LiveMonitor: @unchecked Sendable {
    struct Snapshot: Equatable {
        var width: Int = 0
        var height: Int = 0
        var codec: VideoCodec?
        var frames: Int = 0
        var keyFrames: Int = 0
        var bytes: Int = 0
        var fps: Double = 0
        var waitingForKeyFrame = false
        var message: String?

        var resolutionText: String {
            width > 0 && height > 0 ? "\(width)×\(height)" : "—"
        }
    }

    /// 主线程回调。
    var onSample: ((CMSampleBuffer) -> Void)?
    var onSnapshot: ((Snapshot) -> Void)?

    private let queue = DispatchQueue(label: "luna.live", qos: .userInteractive)
    private var assembler = AnnexBAssembler()
    private var format: CMFormatDescription?
    private var cachedSets: [[UInt8]] = []
    private var cachedCodec: VideoCodec?
    private var stats = Snapshot()
    private var fpsWindowStart = ProcessInfo.processInfo.systemUptime
    private var fpsWindowFrames = 0

    func reset() {
        queue.async { [self] in
            assembler.reset()
            format = nil
            cachedSets = []
            cachedCodec = nil
            stats = Snapshot()
            fpsWindowStart = ProcessInfo.processInfo.systemUptime
            fpsWindowFrames = 0
            publish()
        }
    }

    func ingest(_ chunk: [UInt8]) {
        queue.async { [self] in
            stats.bytes += chunk.count
            for unit in assembler.appendPacket(chunk) {
                deliver(unit)
            }
        }
    }

    // MARK: - 单帧

    private func deliver(_ unit: VideoAccessUnit) {
        if unit.isKeyFrame {
            stats.keyFrames += 1
        }
        if let description = makeFormatDescription(unit) {
            format = description
            let dimensions = CMVideoFormatDescriptionGetDimensions(description)
            stats.width = Int(dimensions.width)
            stats.height = Int(dimensions.height)
            stats.codec = unit.codec
        }
        let ready = format
        guard let ready else {
            // 只在拿到关键帧 + 参数集之前跳帧；这不是错误，等就行
            if !stats.waitingForKeyFrame {
                stats.waitingForKeyFrame = true
                stats.message = "等待关键帧"
                publish()
            }
            return
        }
        guard !unit.nals.isEmpty else { return }
        guard let sample = makeSampleBuffer(unit, format: ready) else { return }

        stats.waitingForKeyFrame = false
        stats.frames += 1
        stats.message = nil
        countFPS()
        let callback = onSample
        DispatchQueue.main.async { callback?(sample) }
        if stats.frames % 5 == 0 { publish() }
    }

    private func countFPS() {
        fpsWindowFrames += 1
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - fpsWindowStart
        if elapsed >= 1.0 {
            stats.fps = Double(fpsWindowFrames) / elapsed
            fpsWindowStart = now
            fpsWindowFrames = 0
            publish()
        }
    }

    private func publish() {
        var snapshot = stats
        snapshot.message = stats.waitingForKeyFrame ? "等待关键帧" : stats.message
        let callback = onSnapshot
        DispatchQueue.main.async { callback?(snapshot) }
    }

    // MARK: - 字节层

    private func makeFormatDescription(_ unit: VideoAccessUnit) -> CMFormatDescription? {
        let sets = unit.parameterSets
        guard sets.count >= (unit.codec == .avc ? 2 : 3) else { return nil }
        // 参数集没变就复用：每帧重建 format description 是白花的开销
        if let cached = format, cachedSets == sets, cachedCodec == unit.codec { return cached }
        var description: CMFormatDescription?
        let buffers = sets.map { Data($0) as NSData }
        let pointers = buffers.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = buffers.map { $0.length }
        let status: OSStatus = pointers.withUnsafeBufferPointer { pointerBuffer in
            sizes.withUnsafeBufferPointer { sizeBuffer in
                if unit.codec == .avc {
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: sets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &description
                    )
                }
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: sets.count,
                    parameterSetPointers: pointerBuffer.baseAddress!,
                    parameterSetSizes: sizeBuffer.baseAddress!,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &description
                )
            }
        }
        if status != noErr {
            stats.message = "参数集无法识别（\(status)）"
            return nil
        }
        cachedSets = sets
        cachedCodec = unit.codec
        return description
    }

    private func makeSampleBuffer(_ unit: VideoAccessUnit, format: CMFormatDescription) -> CMSampleBuffer? {
        let payload = unit.avcc
        guard !payload.isEmpty else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: 0,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }

        let copied = payload.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: payload.count
            )
        }
        guard copied == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .invalid,
            decodeTimeStamp: .invalid
        )
        var size = payload.count
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        guard status == noErr, let sample else {
            stats.message = "建样本失败（\(status)）"
            return nil
        }
        // 直播：拿到就显示，不要等 PTS；否则 invalid 时间戳会让图层一直不画
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let dictionary = (attachments as NSArray).object(at: 0) as? NSMutableDictionary {
            dictionary[kCMSampleAttachmentKey_DisplayImmediately as NSString] = true
        }
        return sample
    }
}
