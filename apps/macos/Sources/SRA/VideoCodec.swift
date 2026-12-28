import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Thread-safe VideoToolbox hardware H.264/HEVC encoder and decoder used by SRA's
/// adaptive graphics pipeline for sustained video and animation frames.
final class VideoToolboxCodec: @unchecked Sendable {
    static let codecH264: UInt8 = 1
    static let codecHEVC: UInt8 = 2
    static let maxWidth: Int = 4096
    static let maxHeight: Int = 2160
    static let maxEncodeRequestBytes: Int = maxWidth * maxHeight * 4 + 17
    static let maxDecodeRequestBytes: Int = 48 * 1024 * 1024
    static let maxNALUCount: Int = 256
    static let maxParameterSets: Int = 16

    static let isAvailable: Bool = {
        VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)
            || VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
            || canCreateSession(codec: kCMVideoCodecType_H264)
    }()

    static let supportsHEVC: Bool = {
        VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
            && canCreateSession(codec: kCMVideoCodecType_HEVC)
    }()

    private static func canCreateSession(codec: CMVideoCodecType) -> Bool {
        var session: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 64,
            height: 64,
            codecType: codec,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        if let session {
            VTCompressionSessionInvalidate(session)
        }
        return status == noErr
    }

    struct CaptureTiming {
        private var previous: Int64?
        private var interval: Double = 1_000_000 / 60
        private var lastRateChange: Int64 = 0
        private var expectedFPS = 60

        mutating func advance(_ mediaUs: UInt64) -> (pts: CMTime, duration: CMTime, rate: Int?) {
            let raw = Int64(clamping: mediaUs)
            let pts = max(raw, (previous ?? -1) + 1)
            let delta = previous.map { pts - $0 } ?? 0
            previous = pts
            // Ignore repeats, forced refreshes and long idle gaps for rate estimation.
            if (4_000...100_000).contains(delta) {
                interval += (Double(delta) - interval) * 0.15
            }
            let rate = min(120, max(10, Int((1_000_000 / interval).rounded())))
            let update = pts - lastRateChange >= 500_000 && abs(rate - expectedFPS) >= 3
            if update {
                lastRateChange = pts
                expectedFPS = rate
            }
            return (CMTime(value: pts, timescale: 1_000_000),
                    CMTime(value: (4_000...100_000).contains(delta) ? delta : Int64(interval), timescale: 1_000_000),
                    update ? rate : nil)
        }
    }

    private final class EncoderState {
        let session: VTCompressionSession
        let width: Int
        let height: Int
        let codec: UInt8
        var timing = CaptureTiming()
        var lastRequestedBitrate: Int?

        init(session: VTCompressionSession, width: Int, height: Int, codec: UInt8) {
            self.session = session
            self.width = width
            self.height = height
            self.codec = codec
        }

        deinit {
            VTCompressionSessionInvalidate(session)
        }
    }

    private final class DecoderState {
        let session: VTDecompressionSession
        let format: CMVideoFormatDescription
        let codec: UInt8
        let width: Int
        let height: Int

        init(
            session: VTDecompressionSession,
            format: CMVideoFormatDescription,
            codec: UInt8,
            width: Int,
            height: Int
        ) {
            self.session = session
            self.format = format
            self.codec = codec
            self.width = width
            self.height = height
        }

        deinit {
            VTDecompressionSessionInvalidate(session)
        }
    }

    private let lock = NSLock()
    private var encoders: [UInt64: EncoderState] = [:]
    private var decoders: [UInt64: DecoderState] = [:]

    func handleRequest(_ operation: String, body: Data) -> Data? {
        switch operation {
        case "video_encode":
            return handleEncodeRequest(body)
        case "video_reset":
            guard let window = try? JSONDecoder().decode(UInt64.self, from: body) else { return nil }
            resetEncoder(window: window)
            return Data()
        case "video_decode":
            return handleDecodeRequest(body)
        case "video_decode_reset":
            guard let window = try? JSONDecoder().decode(UInt64.self, from: body) else { return nil }
            resetDecoder(window: window)
            return Data()
        default:
            return nil
        }
    }

    func resetEncoder(window: UInt64) {
        lock.lock()
        encoders.removeValue(forKey: window)
        lock.unlock()
    }

    func resetDecoder(window: UInt64) {
        lock.lock()
        decoders.removeValue(forKey: window)
        lock.unlock()
    }

    func resetAll() {
        lock.lock()
        encoders.removeAll()
        decoders.removeAll()
        lock.unlock()
    }

    // Binary request: [window: u64 BE][width: u32 BE][height: u32 BE][force_keyframe: u8][rgba...]
    // Binary reply:   [codec: u8][keyframe: u8][annex_b_bytes...]
    private func handleEncodeRequest(_ body: Data) -> Data? {
        guard body.count >= 17 else { return nil }
        let window = readUInt64BE(body, offset: 0)
        let width = Int(readUInt32BE(body, offset: 8))
        let height = Int(readUInt32BE(body, offset: 12))
        let forceKeyframe = body[16] != 0
        let expectedBytes = width * height * 4
        guard width > 0, height > 0, width <= Self.maxWidth, height <= Self.maxHeight,
              body.count == 17 + expectedBytes else {
            return nil
        }
        let rgba = body.subdata(in: 17..<body.count)
        guard let encoded = encode(
            window: window,
            width: width,
            height: height,
            forceKeyframe: forceKeyframe,
            rgba: rgba
        ) else {
            return nil
        }
        var reply = Data(capacity: 2 + encoded.data.count)
        reply.append(encoded.codec)
        reply.append(encoded.keyframe ? 1 : 0)
        reply.append(encoded.data)
        return reply
    }

    // Binary request: [window: u64 BE][width: u32 BE][height: u32 BE][codec: u8][keyframe: u8][annex_b...]
    // Binary reply:   [width: u32 BE][height: u32 BE][rgba...]
    private func handleDecodeRequest(_ body: Data) -> Data? {
        guard body.count > 18 else { return nil }
        let window = readUInt64BE(body, offset: 0)
        let width = Int(readUInt32BE(body, offset: 8))
        let height = Int(readUInt32BE(body, offset: 12))
        let codec = body[16]
        let keyframe = body[17] != 0
        guard width > 0, height > 0, width <= Self.maxWidth, height <= Self.maxHeight else {
            return nil
        }
        let bitstream = body.subdata(in: 18..<body.count)
        guard let rgba = decode(
            window: window,
            width: width,
            height: height,
            codec: codec,
            keyframe: keyframe,
            bitstream: bitstream
        ) else {
            return nil
        }
        var reply = Data(capacity: 8 + rgba.count)
        var w = UInt32(width).bigEndian
        var h = UInt32(height).bigEndian
        reply.append(Data(bytes: &w, count: 4))
        reply.append(Data(bytes: &h, count: 4))
        reply.append(rgba)
        return reply
    }

    func encode(
        window: UInt64,
        width: Int,
        height: Int,
        forceKeyframe: Bool,
        rgba: Data
    ) -> (codec: UInt8, keyframe: Bool, data: Data)? {
        guard width > 0, height > 0, width <= Self.maxWidth, height <= Self.maxHeight,
              rgba.count == width * height * 4 else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }

        let state: EncoderState
        if let existing = encoders[window], existing.width == width, existing.height == height {
            state = existing
        } else {
            guard let created = makeEncoder(width: width, height: height) else { return nil }
            encoders[window] = created
            state = created
        }

        guard let pixelBuffer = makePixelBuffer(width: width, height: height, rgba: rgba) else {
            return nil
        }

        let (pts, duration, rate) = state.timing.advance(DispatchTime.now().uptimeNanoseconds / 1_000)
        if let rate {
            VTSessionSetProperty(state.session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: rate))
        }

        let properties: CFDictionary? = forceKeyframe
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil

        var encodedData: Data?
        var isKeyframe = false
        let codec = state.codec
        let encodeStatus = VTCompressionSessionEncodeFrame(
            state.session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            let key = Self.isSampleKeyframe(sampleBuffer)
            if let annexB = Self.extractAnnexB(from: sampleBuffer, codec: codec, includeParameterSets: key) {
                encodedData = annexB
                isKeyframe = key
            }
        }
        guard encodeStatus == noErr else {
            encoders.removeValue(forKey: window)
            return nil
        }
        let completeStatus = VTCompressionSessionCompleteFrames(state.session, untilPresentationTimeStamp: pts)
        guard completeStatus == noErr, let encodedData, !encodedData.isEmpty else {
            encoders.removeValue(forKey: window)
            return nil
        }
        return (codec: codec, keyframe: isKeyframe, data: encodedData)
    }

    func decode(
        window: UInt64,
        width: Int,
        height: Int,
        codec: UInt8,
        keyframe: Bool,
        bitstream: Data
    ) -> Data? {
        guard width > 0, height > 0, width <= Self.maxWidth, height <= Self.maxHeight,
              codec == Self.codecH264 || codec == Self.codecHEVC else {
            return nil
        }
        guard let nalus = Self.parseAnnexB(bitstream), !nalus.isEmpty else { return nil }

        lock.lock()
        defer { lock.unlock() }

        let (paramSets, sliceNALUs) = Self.partitionNALUs(nalus, codec: codec)
        guard !sliceNALUs.isEmpty else { return nil }

        var state = decoders[window]
        if keyframe || state == nil || state?.codec != codec || state?.width != width || state?.height != height {
            if let format = Self.makeFormatDescription(codec: codec, parameterSets: paramSets),
               let session = Self.makeDecoder(format: format) {
                let created = DecoderState(
                    session: session,
                    format: format,
                    codec: codec,
                    width: width,
                    height: height
                )
                decoders[window] = created
                state = created
            } else if state == nil || state?.codec != codec || state?.width != width || state?.height != height {
                return nil
            }
        }
        guard let active = state else { return nil }

        guard let sampleBuffer = Self.makeSampleBuffer(from: sliceNALUs, format: active.format) else {
            return nil
        }

        var outputRGBA: Data?
        let status = VTDecompressionSessionDecodeFrame(
            active.session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: nil
        ) { decodeStatus, _, imageBuffer, _, _ in
            guard decodeStatus == noErr, let imageBuffer else { return }
            outputRGBA = Self.extractRGBA(from: imageBuffer, expectedWidth: width, expectedHeight: height)
        }
        guard status == noErr else {
            decoders.removeValue(forKey: window)
            return nil
        }
        _ = VTDecompressionSessionWaitForAsynchronousFrames(active.session)
        return outputRGBA
    }

    func encodePixelBuffer(
        window: UInt64,
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        forceKeyframe: Bool,
        mediaUs: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000,
        preferHEVC: Bool = true,
        bitratePercent: Int = 100,
        desktop: Bool = false
    ) -> (codec: UInt8, keyframe: Bool, data: Data, encodeUs: UInt32)? {
        guard width >= 2, height >= 2, width <= Self.maxWidth, height <= Self.maxHeight else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }

        let useHEVC = preferHEVC && Self.supportsHEVC
        let expectedCodec = useHEVC ? Self.codecHEVC : Self.codecH264
        let state: EncoderState
        var needKeyframe = forceKeyframe
        if let existing = encoders[window], existing.width == width, existing.height == height,
           existing.codec == expectedCodec {
            state = existing
        } else {
            guard let created = makeEncoder(width: width, height: height, preferHEVC: useHEVC) else { return nil }
            encoders[window] = created
            state = created
            needKeyframe = true
        }

        Self.applyBitrate(to: state, percent: bitratePercent, desktop: desktop)
        let start = CFAbsoluteTimeGetCurrent()
        let (pts, duration, rate) = state.timing.advance(mediaUs)
        if let rate {
            VTSessionSetProperty(state.session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: rate))
        }

        let properties: CFDictionary? = needKeyframe
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil

        var encodedData: Data?
        var isKeyframe = false
        let codec = state.codec
        let encodeStatus = VTCompressionSessionEncodeFrame(
            state.session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            let key = Self.isSampleKeyframe(sampleBuffer)
            if let annexB = Self.extractAnnexB(from: sampleBuffer, codec: codec, includeParameterSets: key) {
                encodedData = annexB
                isKeyframe = key
            }
        }
        guard encodeStatus == noErr else {
            encoders.removeValue(forKey: window)
            return nil
        }
        let completeStatus = VTCompressionSessionCompleteFrames(state.session, untilPresentationTimeStamp: pts)
        guard completeStatus == noErr, let encodedData, !encodedData.isEmpty else {
            encoders.removeValue(forKey: window)
            return nil
        }
        let elapsedUs = UInt32(min(Double(UInt32.max), max(0, (CFAbsoluteTimeGetCurrent() - start) * 1_000_000)))
        return (codec: codec, keyframe: isKeyframe, data: encodedData, encodeUs: elapsedUs)
    }

    private func makeEncoder(width: Int, height: Int, preferHEVC: Bool = false) -> EncoderState? {
        let useHEVC = preferHEVC && Self.supportsHEVC
        let codecType: CMVideoCodecType = useHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let codecTag = useHEVC ? Self.codecHEVC : Self.codecH264
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codecType,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else { return nil }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 1))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 60))
        if useHEVC {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_ProfileLevel,
                value: kVTProfileLevel_HEVC_Main_AutoLevel
            )
        } else {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_ProfileLevel,
                value: kVTProfileLevel_H264_Main_AutoLevel
            )
        }
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
            value: NSNumber(value: 120)
        )
        let state = EncoderState(session: session, width: width, height: height, codec: codecTag)
        Self.applyBitrate(to: state, percent: 100)
        VTCompressionSessionPrepareToEncodeFrames(session)
        return state
    }

    static func targetBitrate(width: Int, height: Int, hevc: Bool, percent: Int, desktop: Bool = false) -> Int {
        let ceiling = desktop ? 32_000_000 : 25_000_000
        let normal = max(4_000_000, min(ceiling, width * height * (hevc ? 6 : 8)))
        return max(1_000_000, normal * min(100, max(10, percent)) / 100)
    }

    private static func applyBitrate(to state: EncoderState, percent: Int, desktop: Bool = false) {
        let bitrate = targetBitrate(width: state.width, height: state.height,
                                    hevc: state.codec == codecHEVC, percent: percent, desktop: desktop)
        guard state.lastRequestedBitrate != bitrate else { return }
        // Keep the reference chain intact even when a codec rejects live changes.
        let status = VTSessionSetProperty(state.session, key: kVTCompressionPropertyKey_AverageBitRate,
                                          value: NSNumber(value: bitrate))
        state.lastRequestedBitrate = bitrate
        if status != noErr {
            StageDiagnostics.record(.host, .bitrateRejected, code: Int(status))
        }
    }

    private static func makeDecoder(format: CMVideoFormatDescription) -> VTDecompressionSession? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]
        let spec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        return status == noErr ? session : nil
    }

    private func makePixelBuffer(width: Int, height: Int, rgba: Data) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let dstStride = CVPixelBufferGetBytesPerRow(buffer)
        let dst = base.assumingMemoryBound(to: UInt8.self)
        let srcStride = width * 4
        rgba.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let sRow = src.advanced(by: y * srcStride)
                let dRow = dst.advanced(by: y * dstStride)
                for x in 0..<width {
                    let i = x * 4
                    dRow[i] = sRow[i + 2]
                    dRow[i + 1] = sRow[i + 1]
                    dRow[i + 2] = sRow[i]
                    dRow[i + 3] = sRow[i + 3]
                }
            }
        }
        return buffer
    }

    private static func extractRGBA(
        from buffer: CVImageBuffer,
        expectedWidth: Int,
        expectedHeight: Int
    ) -> Data? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width == expectedWidth, height == expectedHeight else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRow(buffer)
        let src = base.assumingMemoryBound(to: UInt8.self)
        let dstStride = width * 4
        var rgba = Data(count: height * dstStride)
        rgba.withUnsafeMutableBytes { raw in
            guard let dst = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let sRow = src.advanced(by: y * srcStride)
                let dRow = dst.advanced(by: y * dstStride)
                for x in 0..<width {
                    let i = x * 4
                    dRow[i] = sRow[i + 2]
                    dRow[i + 1] = sRow[i + 1]
                    dRow[i + 2] = sRow[i]
                    dRow[i + 3] = 255
                }
            }
        }
        return rgba
    }

    private static func isSampleKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        return !notSync
    }

    private static func extractAnnexB(
        from sampleBuffer: CMSampleBuffer,
        codec: UInt8,
        includeParameterSets: Bool
    ) -> Data? {
        let startCode: [UInt8] = [0, 0, 0, 1]
        var output = Data()

        if includeParameterSets, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if codec == codecH264 {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: nil
                )
                for index in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        format,
                        parameterSetIndex: index,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    )
                    if status == noErr, let ptr, size > 0 {
                        output.append(contentsOf: startCode)
                        output.append(ptr, count: size)
                    }
                }
            } else if codec == codecHEVC {
                var count = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: nil
                )
                for index in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        format,
                        parameterSetIndex: index,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    )
                    if status == noErr, let ptr, size > 0 {
                        output.append(contentsOf: startCode)
                        output.append(ptr, count: size)
                    }
                }
            }
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: totalLength)
        guard CMBlockBufferCopyDataBytes(
            blockBuffer,
            atOffset: 0,
            dataLength: totalLength,
            destination: &buffer
        ) == kCMBlockBufferNoErr else {
            return nil
        }

        var offset = 0
        while offset + 4 <= totalLength {
            let naluLength =
                (Int(buffer[offset]) << 24)
                | (Int(buffer[offset + 1]) << 16)
                | (Int(buffer[offset + 2]) << 8)
                | Int(buffer[offset + 3])
            offset += 4
            guard naluLength > 0, offset + naluLength <= totalLength else { return nil }
            output.append(contentsOf: startCode)
            output.append(contentsOf: buffer[offset..<(offset + naluLength)])
            offset += naluLength
        }
        return output.isEmpty ? nil : output
    }

    static func parseAnnexB(_ data: Data) -> [Data]? {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var nalus: [Data] = []
            var i = 0
            var naluStart: Int?

            while i < count {
                let startCodeLen: Int
                if i + 3 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    startCodeLen = 4
                } else if i + 2 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                    startCodeLen = 3
                } else {
                    i += 1
                    continue
                }
                if let start = naluStart, i > start {
                    guard nalus.count < maxNALUCount else { return nil }
                    nalus.append(data[(data.startIndex + start)..<(data.startIndex + i)])
                }
                i += startCodeLen
                naluStart = i
            }
            if let start = naluStart, count > start {
                guard nalus.count < maxNALUCount else { return nil }
                nalus.append(data[(data.startIndex + start)..<data.endIndex])
            }
            return nalus
        }
    }

    static func partitionNALUs(_ nalus: [Data], codec: UInt8) -> ([Data], [Data]) {
        var params: [Data] = []
        var slices: [Data] = []
        for nalu in nalus where !nalu.isEmpty {
            if codec == codecH264 {
                let naluType = nalu[nalu.startIndex] & 0x1f
                if naluType == 7 || naluType == 8 {
                    params.append(nalu)
                } else {
                    slices.append(nalu)
                }
            } else {
                let naluType = (nalu[nalu.startIndex] >> 1) & 0x3f
                if naluType == 32 || naluType == 33 || naluType == 34 {
                    params.append(nalu)
                } else {
                    slices.append(nalu)
                }
            }
        }
        return (params, slices)
    }

    static func makeFormatDescription(
        codec: UInt8,
        parameterSets: [Data]
    ) -> CMVideoFormatDescription? {
        guard parameterSets.count >= (codec == codecHEVC ? 3 : 2),
              parameterSets.count <= maxParameterSets else { return nil }
        var buffers: [UnsafeMutablePointer<UInt8>] = []
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        defer {
            for buf in buffers { buf.deallocate() }
        }
        for set in parameterSets {
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: buf, count: set.count)
            buffers.append(buf)
            pointers.append(UnsafePointer(buf))
            sizes.append(set.count)
        }
        var format: CMVideoFormatDescription?
        let status: OSStatus
        if codec == codecH264 {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &format
            )
        } else {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &format
            )
        }
        return status == noErr ? format : nil
    }

    // Parse and assemble on the proxy's serial reader, in bitstream order.
    // The block is immutable once published to the main actor.
    struct DisplayPacket: @unchecked Sendable {
        let parameters: [Data]
        let block: CMBlockBuffer

        init?(_ data: Data, codec: UInt8) {
            guard codec == codecH264 || codec == codecHEVC, let nalus = parseAnnexB(data) else { return nil }
            let (parameters, slices) = partitionNALUs(nalus, codec: codec)
            guard let block = makeBlock(slices) else { return nil }
            // Retain only the small decoder parameters beyond this frame.
            self.parameters = parameters.map { parameter in
                parameter.withUnsafeBytes { Data($0) }
            }
            self.block = block
        }
    }

    private static func makeBlock(_ nalus: [Data]) -> CMBlockBuffer? {
        guard !nalus.isEmpty, nalus.count <= maxNALUCount else { return nil }
        let count = nalus.reduce(0) { $0 + 4 + $1.count }
        guard count <= maxDecodeRequestBytes else { return nil }
        var buffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &buffer
        ) == noErr, let buffer else { return nil }
        var bytes: UnsafeMutablePointer<Int8>?
        var length = 0
        guard CMBlockBufferGetDataPointer(buffer, atOffset: 0, lengthAtOffsetOut: &length,
                                           totalLengthOut: nil, dataPointerOut: &bytes) == noErr,
              length == count, let bytes else { return nil }
        var destination = UnsafeMutableRawPointer(bytes)
        for nalu in nalus {
            guard !nalu.isEmpty else { return nil }
            var size = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &size) { destination.copyMemory(from: $0.baseAddress!, byteCount: 4) }
            destination += 4
            nalu.copyBytes(to: destination.assumingMemoryBound(to: UInt8.self), count: nalu.count)
            destination += nalu.count
        }
        return buffer
    }

    static func makeSampleBuffer(from nalus: [Data], format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard let block = makeBlock(nalus) else { return nil }
        return makeSampleBuffer(block, format: format)
    }

    private static func makeSampleBuffer(_ blockBuffer: CMBlockBuffer, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        let count = CMBlockBufferGetDataLength(blockBuffer)
        var sampleBuffer: CMSampleBuffer?
        var sampleSize = count
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }
        return sampleBuffer
    }

    static func makeDisplaySampleBuffer(
        from packet: DisplayPacket, format: CMVideoFormatDescription, decodeOnly: Bool,
        deadlineNs: UInt64, displayImmediately: Bool = false
    ) -> CMSampleBuffer? {
        // AVSampleBufferDisplayLayer uses host time when no timebase is set.
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(clamping: deadlineNs), timescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var size = CMBlockBufferGetDataLength(packet.block)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: packet.block,
                                        formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                        sampleBufferOut: &result) == noErr, let sampleBuffer = result else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(displayImmediately ? kCFBooleanTrue : kCFBooleanFalse).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                Unmanaged.passUnretained(decodeOnly ? kCFBooleanTrue : kCFBooleanFalse).toOpaque()
            )
        }
        return sampleBuffer
    }

    private func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, offset: offset)) << 32)
            | UInt64(readUInt32BE(data, offset: offset + 4))
    }
}
