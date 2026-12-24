import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import LunaMotionCore
import VideoToolbox

/// 图传解码管线：Annex-B 片段 → 访问单元 → `VTDecompressionSession` → `CVPixelBuffer`。
///
/// 为什么不用 `AVSampleBufferDisplayLayer` 直接喂压缩样本：那条路一旦出错是全静默的
/// （图层一直黑、`status` 还是 `.unknown`），现场没法判断是"没收到码流"还是"解码挂了"。
/// 自己建 `VTDecompressionSession` 能让每一步都拿到 `OSStatus`，出错能写进日志发出来。
/// 渲染交给 `PreviewSurface` 直接把 `CVPixelBuffer` 挂到 `CALayer.contents`，零转换。
///
/// 所有状态都在 `queue` 上改，只有像素帧和统计快照跳回主线程。
final class LiveMonitor: @unchecked Sendable {
    struct Snapshot: Equatable {
        /// 收到的媒体包个数
        var packets = 0
        /// 视频子流字节数
        var bytes = 0
        var frames = 0
        var keyFrames = 0
        var fps: Double = 0
        var width = 0
        var height = 0
        var codec: VideoCodec?
        var parameterSetCount = 0
        var waitingForKeyFrame = false
        var lastError: String?

        var resolutionText: String {
            width > 0 && height > 0 ? "\(width)×\(height)" : "—"
        }

        /// 给界面用的一句话现状。
        var statusText: String {
            if let lastError { return lastError }
            if frames > 0 { return "\(resolutionText) · \(String(format: "%.0f", fps)) fps · \(codec?.title ?? "?")" }
            if packets == 0 { return "还没收到码流" }
            if waitingForKeyFrame { return "收到 \(packets) 包，等关键帧" }
            return "收到 \(packets) 包，解码未出帧"
        }
    }

    /// 主线程回调：一帧解好的图。
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// 主线程回调：统计。
    var onSnapshot: ((Snapshot) -> Void)?
    /// 主线程回调：要写进日志的行。
    var onLog: ((String) -> Void)?

    private let queue = DispatchQueue(label: "luna.live", qos: .userInteractive)
    private let inFlight = DispatchSemaphore(value: 3)

    private var assembler = AnnexBAssembler()
    private var snapshot = Snapshot()
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private var cachedSets: [[UInt8]] = []
    private var cachedCodec: VideoCodec?
    private var generation = 0
    private var needsKey = true
    private var fpsStart = ProcessInfo.processInfo.systemUptime
    private var fpsFrames = 0
    private var errorCount = 0
    private var hexDumped = 0
    private var loggedWait = false
    private var loggedSession = false

    private final class Ticket {
        let generation: Int
        init(_ generation: Int) { self.generation = generation }
    }

    // MARK: - 入口

    func reset() {
        queue.async { [self] in
            generation += 1
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil
            format = nil
            cachedSets = []
            cachedCodec = nil
            assembler.reset()
            snapshot = Snapshot()
            needsKey = true
            errorCount = 0
            hexDumped = 0
            loggedWait = false
            loggedSession = false
            fpsStart = ProcessInfo.processInfo.systemUptime
            fpsFrames = 0
            publish()
        }
    }

    /// 喂一个媒体包（已剥掉 9 字节内层头）。由链路队列直接调用。
    func ingest(_ chunk: [UInt8]) {
        queue.async { [self] in
            snapshot.packets += 1
            snapshot.bytes += chunk.count
            if hexDumped < 3 {
                hexDumped += 1
                log("媒体包#\(snapshot.packets) \(chunk.count) 字节：\(Self.hex(chunk, limit: 40))")
            }
            for unit in assembler.appendPacket(chunk) {
                handle(unit)
            }
            if snapshot.packets % 15 == 0 { publish() }
        }
    }

    // MARK: - 单帧

    private func handle(_ unit: VideoAccessUnit) {
        snapshot.codec = unit.codec
        snapshot.parameterSetCount = unit.parameterSets.count

        let required = unit.codec == .avc ? 2 : 3
        if unit.parameterSets.count >= required,
           session == nil || cachedSets != unit.parameterSets || cachedCodec != unit.codec {
            rebuild(unit)
        }

        guard let session, let description = format else {
            if !loggedWait {
                loggedWait = true
                snapshot.waitingForKeyFrame = true
                snapshot.lastError = "还没凑齐参数集（当前 \(unit.parameterSets.count)/\(required)）"
                log("等参数集：编码 \(unit.codec.title)，已有 \(unit.parameterSets.count) 个参数集（需要 \(required)）")
                publish()
            }
            return
        }

        if needsKey && !unit.isKeyFrame { return }
        if unit.isKeyFrame {
            needsKey = false
            snapshot.keyFrames += 1
        }
        guard let sample = makeSample(unit, format: description) else { return }
        decode(sample, with: session)
    }

    private func decode(_ sample: CMSampleBuffer, with session: VTDecompressionSession) {
        // 解码器跟不上就丢帧并等下一个关键帧，比排队积压好
        guard inFlight.wait(timeout: .now()) == .success else {
            needsKey = true
            return
        }
        let ticket = Unmanaged.passRetained(Ticket(generation)).toOpaque()
        var infoFlags = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: ticket,
            infoFlagsOut: &infoFlags
        )
        if status != noErr {
            Unmanaged<Ticket>.fromOpaque(ticket).release()
            inFlight.signal()
            report("解码调用失败 status=\(status)")
        }
    }

    private func handleDecoded(_ image: CVImageBuffer?, status: OSStatus, ticket: Ticket) {
        let pixel = image as? CVPixelBuffer
        queue.async { [self] in
            inFlight.signal()
            guard ticket.generation == generation else { return }
            guard status == noErr, let pixel else {
                report("解帧失败 status=\(status)")
                return
            }
            if snapshot.frames == 0 {
                log("第一帧解出来了：\(snapshot.codec?.title ?? "?")")
            }
            snapshot.frames += 1
            snapshot.waitingForKeyFrame = false
            snapshot.lastError = nil
            countFPS()
            let callback = onFrame
            DispatchQueue.main.async { callback?(pixel) }
            if snapshot.frames % 5 == 0 { publish() }
        }
    }

    private func countFPS() {
        fpsFrames += 1
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - fpsStart
        if elapsed >= 1.0 {
            snapshot.fps = Double(fpsFrames) / elapsed
            fpsStart = now
            fpsFrames = 0
            publish()
        }
    }

    // MARK: - 解码器

    private func rebuild(_ unit: VideoAccessUnit) {
        generation += 1
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        needsKey = true
        loggedWait = false

        let sets = unit.parameterSets
        var description: CMFormatDescription?
        var status: OSStatus = -1
        autoreleasepool {
            let buffers = sets.map { Data($0) as NSData }
            let pointers = buffers.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            let sizes = buffers.map { $0.length }
            status = pointers.withUnsafeBufferPointer { pointerBuffer in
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
        }
        guard status == noErr, let description else {
            report("参数集建 format 失败 status=\(status)（编码判定 \(unit.codec.title)，\(sets.count) 个参数集）")
            return
        }

        var created: VTDecompressionSession?
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { context, frameRefcon, status, _, image, _, _ in
                guard let context, let frameRefcon else { return }
                let ticket = Unmanaged<Ticket>.fromOpaque(frameRefcon).takeRetainedValue()
                let monitor = Unmanaged<LiveMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.handleDecoded(image, status: status, ticket: ticket)
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: description,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: &callback,
            decompressionSessionOut: &created
        )
        guard createStatus == noErr, let created else {
            report("建解码器失败 status=\(createStatus)")
            return
        }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        format = description
        cachedSets = sets
        cachedCodec = unit.codec

        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        snapshot.width = Int(dimensions.width)
        snapshot.height = Int(dimensions.height)
        if !loggedSession {
            loggedSession = true
            log("解码器就绪：\(unit.codec.title) \(snapshot.width)×\(snapshot.height)，参数集 \(sets.count) 个")
        }
        publish()
    }

    // MARK: - 样本

    private func makeSample(_ unit: VideoAccessUnit, format: CMFormatDescription) -> CMSampleBuffer? {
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

        var size = payload.count
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        guard status == noErr else {
            report("建样本失败 status=\(status)")
            return nil
        }
        return sample
    }

    // MARK: - 统计与日志

    private func report(_ message: String) {
        errorCount += 1
        snapshot.lastError = message
        // 同一条错误只记前几次，否则日志会被刷满
        if errorCount <= 5 { log(message) }
        publish()
    }

    private func publish() {
        let callback = onSnapshot
        let value = snapshot
        DispatchQueue.main.async { callback?(value) }
    }

    private func log(_ message: String) {
        let callback = onLog
        DispatchQueue.main.async { callback?(message) }
    }

    static func hex(_ bytes: [UInt8], limit: Int) -> String {
        let head = bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
        return bytes.count > limit ? head + " …(共 \(bytes.count) 字节)" : head
    }
}
