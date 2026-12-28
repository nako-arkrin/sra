import Accelerate
import CoreMedia
import OSLog
import ScreenCaptureKit

struct WindowCaptureRequest: Decodable {
    let window: UInt64
    let refresh: Bool
    let allowVideo: Bool
    let bitratePercent: Int
    let legacy: Bool

    private enum CodingKeys: String, CodingKey {
        case window, refresh
        case allowVideo = "allow_video"
        case bitratePercent = "bitrate_percent"
    }

    init(from decoder: Decoder) throws {
        if let window = try? decoder.singleValueContainer().decode(UInt64.self) {
            self.window = window
            refresh = true
            allowVideo = false
            bitratePercent = 100
            legacy = true
        } else {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            window = try values.decode(UInt64.self, forKey: .window)
            refresh = try values.decode(Bool.self, forKey: .refresh)
            allowVideo = try values.decodeIfPresent(Bool.self, forKey: .allowVideo) ?? false
            bitratePercent = try values.decodeIfPresent(Int.self, forKey: .bitratePercent) ?? 100
            legacy = false
        }
    }
}

// Resize the captured pixels only. Input coordinates and the remote desktop mode stay unchanged.
struct CaptureResolution {
    private var reduced = false
    private var since: ContinuousClock.Instant?
    private var lastSample: ContinuousClock.Instant?

    mutating func adjusted(_ size: WindowCaptureSize, percent: Int,
                           now: ContinuousClock.Instant = .now) -> WindowCaptureSize {
        if let lastSample, now - lastSample > .seconds(1) { since = nil }
        lastSample = now
        guard size.useVideo, size.width * size.height > 1_920 * 1_080 else {
            since = nil
            reduced = false
            return size
        }
        let change = reduced ? percent >= 72 : percent <= 42
        if change {
            if let since {
                if now - since >= (reduced ? .seconds(6) : .seconds(2)) {
                    reduced.toggle()
                    self.since = nil
                }
            } else {
                since = now
            }
        } else {
            since = nil
        }
        guard reduced else { return size }
        return WindowCaptureSize(width: size.width * 3 / 4, height: size.height * 3 / 4,
                                 sourceRect: size.sourceRect, opaque: size.opaque, useVideo: true,
                                 stripOpaqueCorners: size.stripOpaqueCorners,
                                 includeChildWindows: size.includeChildWindows, desktop: size.desktop)
    }
}

struct WindowCaptureSize: Equatable {
    let width: Int
    let height: Int
    let sourceRect: CGRect?
    let opaque: Bool
    let useVideo: Bool
    let stripOpaqueCorners: Bool
    let includeChildWindows: Bool
    let desktop: Bool

    init(width: Int, height: Int, sourceRect: CGRect? = nil, opaque: Bool = true,
         useVideo: Bool = false, stripOpaqueCorners: Bool = false,
         includeChildWindows: Bool = false, desktop: Bool = false) {
        if useVideo {
            self.width = max(2, width & ~1)
            self.height = max(2, height & ~1)
        } else {
            self.width = width
            self.height = height
        }
        self.sourceRect = sourceRect
        self.opaque = opaque
        self.useVideo = useVideo
        self.stripOpaqueCorners = stripOpaqueCorners
        self.includeChildWindows = includeChildWindows
        self.desktop = desktop
    }

    static let maxWidth = 4096
    static let maxHeight = 2160

    init(contentSize: CGSize, fallbackFrame: CGRect = .zero, pointPixelScale: CGFloat,
         sourceRect: CGRect? = nil, opaque: Bool = true, useVideo: Bool = false,
         stripOpaqueCorners: Bool = false, includeChildWindows: Bool = false, desktop: Bool = false) {
        let size = (contentSize.width >= 1 && contentSize.height >= 1) ? contentSize : fallbackFrame.size
        let pixelScale = pointPixelScale > 0 ? pointPixelScale : 1
        let scale = min(pixelScale, CGFloat(Self.maxWidth) / max(1, size.width), CGFloat(Self.maxHeight) / max(1, size.height))
        self.init(width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)),
                  sourceRect: sourceRect, opaque: opaque, useVideo: useVideo,
                  stripOpaqueCorners: stripOpaqueCorners, includeChildWindows: includeChildWindows, desktop: desktop)
    }

    init(filter: SCContentFilter, fallbackFrame: CGRect = .zero,
         sourceRect: CGRect? = nil, opaque: Bool = true, useVideo: Bool = false,
         stripOpaqueCorners: Bool = false, includeChildWindows: Bool = false, desktop: Bool = false) {
        let contentSize = sourceRect?.size ?? filter.contentRect.size
        self.init(
            contentSize: contentSize,
            fallbackFrame: fallbackFrame,
            pointPixelScale: CGFloat(filter.pointPixelScale),
            sourceRect: sourceRect,
            opaque: opaque,
            useVideo: useVideo,
            stripOpaqueCorners: stripOpaqueCorners,
            includeChildWindows: includeChildWindows, desktop: desktop
        )
    }

    func configuration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        if let sourceRect { config.sourceRect = sourceRect }
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = !includeChildWindows
        config.ignoreGlobalClipSingleWindow = !includeChildWindows
        config.shouldBeOpaque = opaque
        config.backgroundColor = CGColor.clear
        config.captureResolution = .best
        if #available(macOS 14.2, *) { config.includeChildWindows = includeChildWindows }
        if #available(macOS 15.0, *) { config.presenterOverlayPrivacyAlertSetting = .never }
        config.colorSpaceName = CGColorSpace.sRGB
        config.pixelFormat = useVideo
            ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 16, timescale: 1_000)
        // One buffer may be encoding while the next is retained for the next pull.
        config.queueDepth = 3
        config.scalesToFit = true
        return config
    }

    /// Strips uniform opaque corner matte (e.g. ScreenCaptureKit's white/black fill around rounded native `NSMenu`s)
    /// via a bounded flood-fill from each corner so rounded popovers have exact transparent corners at any radius.
    static func stripCornerMatte(from rgba: UnsafeMutablePointer<UInt8>, width: Int, height: Int, maxRadius: Int = 64) {
        let radius = min(maxRadius, min(width, height) / 2)
        guard radius >= 2 else { return }
        func pixelOffset(_ x: Int, _ y: Int) -> Int { (y * width + x) * 4 }
        // Sample slightly inset (1px) when large enough so a 1px anti-aliased outer border pixel at (0,0)
        // does not prevent detecting a pure-white or pure-black corner matte right inside it.
        let inset = radius >= 4 ? 1 : 0
        let sampleCorners = [
            (inset, inset),
            (width - 1 - inset, inset),
            (inset, height - 1 - inset),
            (width - 1 - inset, height - 1 - inset)
        ]
        let c0 = pixelOffset(sampleCorners[0].0, sampleCorners[0].1)
        let refR = Int(rgba[c0]), refG = Int(rgba[c0 + 1]), refB = Int(rgba[c0 + 2])
        // Only strip when all 4 corners share the same uniform opaque matte (near-white or near-black).
        let isNearBlack = refR <= 10 && refG <= 10 && refB <= 10
        let isNearWhite = refR >= 245 && refG >= 245 && refB >= 245
        guard isNearBlack || isNearWhite else { return }
        let tolerance = 16
        for (cx, cy) in sampleCorners {
            let o = pixelOffset(cx, cy)
            if abs(Int(rgba[o]) - refR) > tolerance || abs(Int(rgba[o + 1]) - refG) > tolerance ||
                abs(Int(rgba[o + 2]) - refB) > tolerance || rgba[o + 3] < 250 { return }
        }
        let corners = [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)]
        var visited = [Bool](repeating: false, count: radius * radius)
        var queue = [(Int, Int)]()
        queue.reserveCapacity(radius * 4)
        for (idxCorner, (cx, cy)) in corners.enumerated() {
            let minX = cx == 0 ? 0 : width - radius
            let minY = cy == 0 ? 0 : height - radius
            visited.withUnsafeMutableBufferPointer { $0.initialize(repeating: false) }
            queue.removeAll(keepingCapacity: true)
            let (sx, sy) = sampleCorners[idxCorner]
            let startLX = sx - minX, startLY = sy - minY
            visited[startLY * radius + startLX] = true
            queue.append((startLX, startLY))
            var head = 0
            while head < queue.count {
                let (lx, ly) = queue[head]
                head += 1
                let x = minX + lx, y = minY + ly
                // A region flowing into the interior is probably actual menu
                // content. Leave it intact rather than punching a square hole.
                if abs(x - cx) == radius - 1 || abs(y - cy) == radius - 1 {
                    queue.removeAll(keepingCapacity: true)
                    break
                }
                for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                    let nx = lx + dx, ny = ly + dy
                    guard nx >= 0, nx < radius, ny >= 0, ny < radius else { continue }
                    let idx = ny * radius + nx
                    guard !visited[idx] else { continue }
                    let gx = minX + nx, gy = minY + ny
                    let no = pixelOffset(gx, gy)
                    let matchesMatte = abs(Int(rgba[no]) - refR) <= tolerance &&
                        abs(Int(rgba[no + 1]) - refG) <= tolerance &&
                        abs(Int(rgba[no + 2]) - refB) <= tolerance
                    // Also clear 1px anti-aliased outer edge pixels directly touching the cleared matte corner.
                    let isOuterEdge = gx == 0 || gy == 0 || gx == width - 1 || gy == height - 1
                    let isBlendedEdge = isOuterEdge && (isNearWhite
                        ? (Int(rgba[no]) >= 180 && Int(rgba[no + 1]) >= 180 && Int(rgba[no + 2]) >= 180)
                        : (Int(rgba[no]) <= 75 && Int(rgba[no + 1]) <= 75 && Int(rgba[no + 2]) <= 75))
                    if matchesMatte || isBlendedEdge {
                        visited[idx] = true
                        queue.append((nx, ny))
                    }
                }
            }
            for (lx, ly) in queue {
                let o = pixelOffset(minX + lx, minY + ly)
                rgba[o] = 0; rgba[o + 1] = 0; rgba[o + 2] = 0; rgba[o + 3] = 0
            }
        }
    }
}

enum WindowCaptureFrame: Equatable {
    case frame(Data)
    case unchanged
    case unavailable
    case failed
}

@MainActor
protocol WindowFrameSource: AnyObject {
    func start(size: WindowCaptureSize) async throws
    func resize(to size: WindowCaptureSize) async throws
    func updateFilter(_ filter: SCContentFilter) async throws
    func stop() async
    func frame(refresh: Bool, bitratePercent: Int) async -> WindowCaptureFrame
}

extension WindowFrameSource {
    func updateFilter(_ filter: SCContentFilter) async throws {}
}

@MainActor
final class WindowCapturePool {
    private var captures: [UInt64: WindowCapture] = [:]
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    func frame(window: UInt64, size: WindowCaptureSize, refresh: Bool, bitratePercent: Int = 100,
               makeSource: () -> any WindowFrameSource, screenshot: () async -> Data?) async -> WindowCaptureFrame {
        let capture: WindowCapture
        if let existing = captures[window], !existing.retryDue {
            capture = existing
        } else {
            // A failed SCStream delegate can still receive callbacks. Isolate retries
            // with a fresh source, filter, delegate and keyframe state.
            let delay = captures[window]?.retryDelay ?? 1
            captures[window]?.stop()
            capture = WindowCapture(source: makeSource(), size: size, window: window, now: now, retryDelay: delay)
            captures[window] = capture
        }
        let frame = await capture.frame(size: size, refresh: refresh, bitratePercent: bitratePercent, screenshot: screenshot)
        return captures[window] === capture ? frame : .unavailable
    }

    func updateFilter(window: UInt64, filter: SCContentFilter) {
        captures[window]?.updateFilter(filter)
    }

    func stop(window: UInt64) {
        captures.removeValue(forKey: window)?.stop()
    }

    func retain(windows: Set<UInt64>) {
        for window in Array(captures.keys) where !windows.contains(window) {
            stop(window: window)
        }
    }
}

@MainActor
private final class WindowCapture {
    private let source: any WindowFrameSource
    private let window: UInt64
    private var size: WindowCaptureSize
    private var resolution = CaptureResolution()
    private var started = false
    private var stopped = false
    private var retryAt: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant
    private(set) var retryDelay: Int
    private var fallback: Bool { retryAt != nil }
    var retryDue: Bool { transition == nil && retryAt.map { now() >= $0 } == true }

    private func enterFallback() {
        retryAt = now().advanced(by: .seconds(retryDelay))
        retryDelay = min(8, retryDelay * 2)
    }
    private var transition: Task<Void, Never>?

    init(source: any WindowFrameSource, size: WindowCaptureSize, window: UInt64,
         now: @escaping () -> ContinuousClock.Instant, retryDelay: Int) {
        self.now = now
        self.retryDelay = retryDelay
        self.source = source
        self.size = size
        self.window = window
    }

    func frame(size: WindowCaptureSize, refresh: Bool, bitratePercent: Int, screenshot: () async -> Data?) async -> WindowCaptureFrame {
        guard !stopped else { return .unavailable }
        if !fallback {
            if transition != nil { return .unchanged }
            let size = resolution.adjusted(size, percent: bitratePercent)
            if !started || size != self.size {
                self.size = size
                transition = Task {
                    defer { transition = nil }
                    do {
                        if started {
                            try await source.resize(to: size)
                        } else {
                            try await source.start(size: size)
                            started = true
                            StageDiagnostics.record(.host, .streamStarted, window: self.window)
                        }
                    } catch {
                        StageDiagnostics.record(.host, .streamError, started ? .resize : .start,
                                                window: self.window, code: (error as NSError).code)
                        StageDiagnostics.record(.host, .streamFallback, .failed, window: self.window)
                        enterFallback()
                        if started {
                            await source.stop()
                            started = false
                        }
                    }
                }
                return .unchanged
            }
            let frame = await source.frame(refresh: refresh, bitratePercent: bitratePercent)
            guard !stopped else { return .unavailable }
            if case .frame = frame { retryDelay = 1 }
            if frame != .failed { return frame }
            StageDiagnostics.record(.host, .streamFallback, .unavailable, window: self.window)
            enterFallback()
            started = false
            await source.stop()
        }
        guard !stopped, let bytes = await screenshot(), !stopped else { return .unavailable }
        return .frame(bytes)
    }

    func updateFilter(_ filter: SCContentFilter) {
        guard !stopped, !fallback else { return }
        let source = self.source
        Task {
            try? await source.updateFilter(filter)
        }
    }

    func stop() {
        stopped = true
        let pending = transition
        Task {
            await pending?.value
            if started {
                started = false
                await source.stop()
            }
        }
    }
}

@MainActor
final class ScreenCaptureFrameSource: WindowFrameSource {
    private var filter: SCContentFilter
    private let output: WindowStreamOutput
    private var stream: SCStream?

    init(filter: SCContentFilter, window: UInt64, videoCodec: VideoToolboxCodec? = nil,
         frameReady: @escaping @Sendable () -> Void = {}) {
        self.filter = filter
        output = WindowStreamOutput(window: window, videoCodec: videoCodec, frameReady: frameReady)
    }

    func start(size: WindowCaptureSize) async throws {
        output.expect(size)
        let stream = SCStream(filter: filter, configuration: size.configuration(), delegate: output)
        try stream.addStreamOutput(output, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "SRA.WindowCapture", qos: .userInitiated))
        try await stream.startCapture()
        self.stream = stream
    }

    func resize(to size: WindowCaptureSize) async throws {
        output.expect(size)
        try await stream?.updateConfiguration(size.configuration())
    }

    func updateFilter(_ filter: SCContentFilter) async throws {
        self.filter = filter
        try await stream?.updateContentFilter(filter)
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        output.clear()
        try? await stream.stopCapture()
    }

    func frame(refresh: Bool, bitratePercent: Int) async -> WindowCaptureFrame {
        await output.readFrame(refresh: refresh, bitratePercent: bitratePercent)
    }
}

final class WindowStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let encodeQueue = DispatchQueue(label: "SRA.VideoEncode", qos: .userInteractive)
    private let window: UInt64?
    private let videoCodec: VideoToolboxCodec?
    private let lock = NSLock()
    private var size: WindowCaptureSize?
    private var latest: Data?
    private var fresh = false
    private let frameReady: @Sendable () -> Void
    private var generation: UInt64 = 0
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestMediaUs: UInt64 = 0
    private var forceNextKeyframe = true
    private var failed = false
    private var waitingSince: ContinuousClock.Instant?

    init(window: UInt64? = nil, videoCodec: VideoToolboxCodec? = nil,
         frameReady: @escaping @Sendable () -> Void = {}) {
        self.window = window
        self.videoCodec = videoCodec
        self.frameReady = frameReady
    }

    func expect(_ size: WindowCaptureSize) {
        lock.withLock {
            self.size = size
            latest = nil
            fresh = false
            generation &+= 1
            latestPixelBuffer = nil
            forceNextKeyframe = true
            waitingSince = .now
        }
    }

    func clear() {
        let win = window
        lock.withLock {
            size = nil
            latest = nil
            fresh = false
            generation &+= 1
            latestPixelBuffer = nil
            forceNextKeyframe = true
            waitingSince = nil
        }
        if let win { videoCodec?.resetEncoder(window: win) }
    }

    // Run synchronous VideoToolbox work on a dedicated userInteractive queue away from MainActor
    // and the Swift cooperative pool so 60 FPS full-screen encoding never stalls UI or window scans.
    func readFrame(refresh: Bool, bitratePercent: Int) async -> WindowCaptureFrame {
        await withCheckedContinuation { continuation in
            encodeQueue.async { [self] in
                continuation.resume(returning: self.frame(refresh: refresh, bitratePercent: bitratePercent))
            }
        }
    }

    func frame(refresh: Bool, bitratePercent: Int = 100) -> WindowCaptureFrame {
        lock.lock()
        if failed || waitingSince.map({ $0.duration(to: .now) >= .seconds(2) }) == true {
            lock.unlock()
            return .failed
        }
        guard fresh || refresh else {
            lock.unlock()
            return .unchanged
        }
        fresh = false
        guard let size, size.useVideo, let window, let videoCodec, let pixel = latestPixelBuffer else {
            let bytes = latest
            lock.unlock()
            return bytes.map(WindowCaptureFrame.frame) ?? .unchanged
        }
        let epoch = generation
        let pts = latestMediaUs
        let force = refresh || forceNextKeyframe
        lock.unlock()

        let encoded = videoCodec.encodePixelBuffer(window: window, pixelBuffer: pixel,
                                                  width: size.width, height: size.height,
                                                  forceKeyframe: force, mediaUs: pts, bitratePercent: bitratePercent, desktop: size.desktop)
        return lock.withLock {
            guard generation == epoch, !failed else { return .unchanged }
            guard let encoded, !force || encoded.keyframe else { return .failed }
            forceNextKeyframe = false
            return .frame(Self.packEncodedVideo(encoded, width: size.width, height: size.height, mediaUs: pts))
        }
    }

    // Coalesce BEFORE encoding. Discarding already encoded deltas would break
    // the decoder reference chain and force large keyframes during congestion.
    func receiveVideo(_ pixel: CVPixelBuffer, mediaUs: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000) {
        let notify = lock.withLock {
            guard !failed, let size, size.useVideo, videoCodec != nil, window != nil,
                  size.width == CVPixelBufferGetWidth(pixel),
                  size.height == CVPixelBufferGetHeight(pixel) else { return false }
            latestMediaUs = mediaUs
            latestPixelBuffer = pixel
            waitingSince = nil
            defer { fresh = true }
            return !fresh
        }
        if notify { frameReady() }
    }

    private static func packEncodedVideo(
        _ encoded: (codec: UInt8, keyframe: Bool, data: Data, encodeUs: UInt32),
        width: Int,
        height: Int, mediaUs: UInt64
    ) -> Data {
        var packet = Data(capacity: 23 + encoded.data.count)
        packet.append(1) // Magic prefix 0x01 = encoded video frame
        packet.append(encoded.codec)
        packet.append(encoded.keyframe ? 1 : 0)
        var w = UInt32(width).bigEndian
        var h = UInt32(height).bigEndian
        var us = encoded.encodeUs.bigEndian
        packet.append(Data(bytes: &w, count: 4))
        packet.append(Data(bytes: &h, count: 4))
        packet.append(Data(bytes: &us, count: 4))
        var pts = mediaUs.bigEndian
        packet.append(Data(bytes: &pts, count: 8))
        packet.append(encoded.data)
        return packet
    }

    func receive(status: SCFrameStatus, size: WindowCaptureSize, pixels: () -> Data?) {
        guard status == .complete,
              lock.withLock({ self.size?.width == size.width && self.size?.height == size.height && !failed }),
              let data = pixels() else { return }
        let notify = lock.withLock {
            guard self.size?.width == size.width && self.size?.height == size.height,
                  self.size?.useVideo == false, !failed else { return false }
            latest = data
            waitingSince = nil
            defer { fresh = true }
            return !fresh
        }
        if notify { frameReady() }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        if let window {
            StageDiagnostics.record(.host, .streamStopped, window: window, code: (error as NSError).code)
        }
        lock.withLock {
            failed = true
            latest = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw),
              let buffer = sampleBuffer.imageBuffer else { return }
        guard status == .complete else { return }
        let bufWidth = CVPixelBufferGetWidth(buffer)
        let bufHeight = CVPixelBufferGetHeight(buffer)
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            receiveVideo(buffer, mediaUs: MediaCaptureTime.microseconds(sampleBuffer.presentationTimeStamp))
            return
        }
        let stripCorners = lock.withLock { self.size?.stripOpaqueCorners == true }
        let size = WindowCaptureSize(width: bufWidth, height: bufHeight, stripOpaqueCorners: stripCorners)
        receive(status: status, size: size) { Self.rgba(buffer, size: size) }
    }

    static func rgba(_ buffer: CVPixelBuffer, size: WindowCaptureSize) -> Data? {
        let width = size.width, height = size.height
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              width > 0, height > 0, width <= WindowCaptureSize.maxWidth, height <= WindowCaptureSize.maxHeight,
              width == CVPixelBufferGetWidth(buffer), height == CVPixelBufferGetHeight(buffer),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let header = [UInt32(width).bigEndian, UInt32(height).bigEndian]
        var data = Data(count: 8 + width * height * 4)
        let result = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let output = bytes.baseAddress!
            header.withUnsafeBytes { output.copyMemory(from: $0.baseAddress!, byteCount: 8) }
            var source = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                       rowBytes: CVPixelBufferGetBytesPerRow(buffer))
            var destination = vImage_Buffer(data: output.advanced(by: 8), height: source.height, width: source.width,
                                            rowBytes: width * 4)
            let status = vImagePermuteChannels_ARGB8888(&source, &destination, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags))
            if status == kvImageNoError && size.stripOpaqueCorners {
                WindowCaptureSize.stripCornerMatte(from: output.advanced(by: 8).assumingMemoryBound(to: UInt8.self),
                                                   width: width, height: height)
            }
            return status
        }
        return result == kvImageNoError ? data : nil
    }
}
