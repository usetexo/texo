import AppKit
import CoreImage
import CoreMedia
import VideoToolbox

/// A bounded H.264 decoder. VideoToolbox handles inter-frame decoding; only the
/// newest decoded image is delivered to the UI, never a backlog of old pictures.
final class RemoteVideoDecoder: @unchecked Sendable {
    struct Frame: @unchecked Sendable { let image: NSImage }
    private let queue = DispatchQueue(label: "ctx.remote-browser.video", qos: .userInteractive)
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var generation = UUID()
    private var decodingGeneration = UUID()
    private var pending = 0
    private var needsKey = true
    private var latest: Frame?
    private var deliveryScheduled = false
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sps = Data(), pps = Data()
    private var sequence: Int64 = 0
    private let onFrame: @MainActor @Sendable (Frame) -> Void
    init(onFrame: @escaping @MainActor @Sendable (Frame) -> Void) { self.onFrame = onFrame }
    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    func submit(_ data: Data) {
        guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { return }
        let units = Self.units(data)
        let key = units.contains { $0.first.map { $0 & 31 == 5 } ?? false }
        lock.lock()
        guard pending < 16, !needsKey || key else { needsKey = true; lock.unlock(); return }
        needsKey = false; pending += 1
        let token = generation
        lock.unlock()
        queue.async { [self] in
            lock.lock(); let current = generation == token; pending = max(0, pending - 1); lock.unlock()
            if current { lock.lock(); decodingGeneration = token; lock.unlock(); decode(units) }
        }
    }
    func reset() {
        lock.lock(); generation = UUID(); needsKey = true; latest = nil; lock.unlock()
        queue.async { [self] in invalidate(); sps = Data(); pps = Data(); sequence = 0 }
    }
    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil; format = nil
    }
    static func units(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(Int, Int)] = []
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 1 {
                starts.append((i, i+3)); i += 3
            } else if i + 4 <= bytes.count && bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 0 && bytes[i+3] == 1 {
                starts.append((i, i+4)); i += 4
            } else { i += 1 }
        }
        return starts.enumerated().compactMap { n, start in
            let end = n+1 < starts.count ? starts[n+1].0 : bytes.count
            return end > start.1 ? Data(bytes[start.1..<end]) : nil
        }
    }
    private func decode(_ units: [Data]) {
        var changed = false
        for unit in units {
            switch (unit.first ?? 0) & 31 {
            case 7: if unit != sps { sps = unit; changed = true }
            case 8: if unit != pps { pps = unit; changed = true }
            default: break
            }
        }
        if changed { invalidate() }
        guard !sps.isEmpty, !pps.isEmpty else { return }
        if session == nil {
            var description: CMFormatDescription?
            let status = sps.withUnsafeBytes { a in pps.withUnsafeBytes { b in
                let pointers = [a.baseAddress!.assumingMemoryBound(to: UInt8.self), b.baseAddress!.assumingMemoryBound(to: UInt8.self)]
                let lengths = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { pointers in lengths.withUnsafeBufferPointer { lengths in
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: 2, parameterSetPointers: pointers.baseAddress!, parameterSetSizes: lengths.baseAddress!,
                        nalUnitHeaderLength: 4, formatDescriptionOut: &description)
                } }
            } }
            guard status == noErr, let description else { return }
            let size = CMVideoFormatDescriptionGetDimensions(description)
            guard (1...1920).contains(size.width), (1...1200).contains(size.height) else { return }
            format = description
            var callback = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { ref, _, status, _, pixel, _, _ in
                guard status == noErr, let ref, let pixel else { return }
                Unmanaged<RemoteVideoDecoder>.fromOpaque(ref).takeUnretainedValue().deliver(pixel)
            }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
            let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
            let decoder = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
            guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: description,
                decoderSpecification: decoder, imageBufferAttributes: attributes, outputCallback: &callback,
                decompressionSessionOut: &session) == noErr else { invalidate(); return }
        }
        guard let session, let format else { return }
        var avcc = Data()
        for unit in units where [1, 5, 6].contains(Int((unit.first ?? 0) & 31)) {
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }; avcc.append(unit)
        }
        guard !avcc.isEmpty else { return }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: avcc.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
            let block else { return }
        let copied = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        guard copied == noErr else { return }
        sequence += 1
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 15),
            presentationTimeStamp: CMTime(value: sequence, timescale: 15), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?, size = avcc.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample else { return }
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], frameRefcon: nil, infoFlagsOut: nil)
        if status != noErr { lock.lock(); needsKey = true; lock.unlock() }
    }
    private func deliver(_ pixel: CVImageBuffer) {
        lock.lock(); let token = decodingGeneration; let valid = token == generation; lock.unlock()
        guard valid else { return }
        let ci = CIImage(cvPixelBuffer: pixel)
        guard let cg = context.createCGImage(ci, from: ci.extent) else { return }
        let frame = Frame(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
        lock.lock(); guard generation == token else { lock.unlock(); return }; latest = frame
        if deliveryScheduled { lock.unlock(); return }
        deliveryScheduled = true; lock.unlock()
        DispatchQueue.main.async { [self] in
            lock.lock(); let frame = latest; latest = nil; deliveryScheduled = false; lock.unlock()
            if let frame { onFrame(frame) }
        }
    }
}
