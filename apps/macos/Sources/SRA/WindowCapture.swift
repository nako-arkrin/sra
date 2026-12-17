import Accelerate
import CoreMedia
import OSLog
import ScreenCaptureKit

struct WindowCaptureRequest: Decodable {
    let window: UInt64
    let refresh: Bool
    let legacy: Bool

    private enum CodingKeys: CodingKey { case window, refresh }

    init(from decoder: Decoder) throws {
        if let window = try? decoder.singleValueContainer().decode(UInt64.self) {
            self.window = window
            refresh = true
            legacy = true
        } else {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            window = try values.decode(UInt64.self, forKey: .window)
            refresh = try values.decode(Bool.self, forKey: .refresh)
            legacy = false
        }
    }
}

struct WindowCaptureSize: Equatable {
    let width: Int
    let height: Int
    let sourceRect: CGRect?
    let opaque: Bool

    init(width: Int, height: Int, sourceRect: CGRect? = nil, opaque: Bool = true) {
        self.width = width
        self.height = height
        self.sourceRect = sourceRect
        self.opaque = opaque
    }

    static let maxWidth = 4096
    static let maxHeight = 2160

    init(contentSize: CGSize, fallbackFrame: CGRect = .zero, pointPixelScale: CGFloat,
         sourceRect: CGRect? = nil, opaque: Bool = true) {
        let size = (contentSize.width >= 1 && contentSize.height >= 1) ? contentSize : fallbackFrame.size
        let pixelScale = pointPixelScale > 0 ? pointPixelScale : 1
        let scale = min(pixelScale, CGFloat(Self.maxWidth) / max(1, size.width), CGFloat(Self.maxHeight) / max(1, size.height))
        self.init(width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)),
                  sourceRect: sourceRect, opaque: opaque)
    }

    init(filter: SCContentFilter, fallbackFrame: CGRect = .zero,
         sourceRect: CGRect? = nil, opaque: Bool = true) {
        let contentSize = sourceRect?.size ?? filter.contentRect.size
        self.init(
            contentSize: contentSize,
            fallbackFrame: fallbackFrame,
            pointPixelScale: CGFloat(filter.pointPixelScale),
            sourceRect: sourceRect,
            opaque: opaque
        )
    }

    func configuration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        if let sourceRect { config.sourceRect = sourceRect }
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.shouldBeOpaque = opaque
        config.captureResolution = .best
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        if #available(macOS 15.0, *) { config.presenterOverlayPrivacyAlertSetting = .never }
        config.colorSpaceName = CGColorSpace.sRGB
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 16, timescale: 1_000)
        config.queueDepth = 3
        config.scalesToFit = true
        return config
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
    func frame(refresh: Bool) -> WindowCaptureFrame
}

extension WindowFrameSource {
    func updateFilter(_ filter: SCContentFilter) async throws {}
}

@MainActor
final class WindowCapturePool {
    private var captures: [UInt64: WindowCapture] = [:]

    func frame(window: UInt64, size: WindowCaptureSize, refresh: Bool,
               makeSource: () -> any WindowFrameSource, screenshot: () async -> Data?) async -> WindowCaptureFrame {
        let capture: WindowCapture
        if let existing = captures[window] {
            capture = existing
        } else {
            capture = WindowCapture(source: makeSource(), size: size, window: window)
            captures[window] = capture
        }
        let frame = await capture.frame(size: size, refresh: refresh, screenshot: screenshot)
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
    private var started = false
    private var stopped = false
    private var fallback = false
    private var transition: Task<Void, Never>?

    init(source: any WindowFrameSource, size: WindowCaptureSize, window: UInt64) {
        self.source = source
        self.size = size
        self.window = window
    }

    func frame(size: WindowCaptureSize, refresh: Bool, screenshot: () async -> Data?) async -> WindowCaptureFrame {
        guard !stopped else { return .unavailable }
        if !fallback {
            if transition != nil { return .unchanged }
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
                        fallback = true
                        if started {
                            await source.stop()
                            started = false
                        }
                    }
                }
                return .unchanged
            }
            let frame = source.frame(refresh: refresh)
            if frame != .failed { return frame }
            StageDiagnostics.record(.host, .streamFallback, .unavailable, window: self.window)
            fallback = true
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

    init(filter: SCContentFilter, window: UInt64) {
        self.filter = filter
        output = WindowStreamOutput(window: window)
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

    func frame(refresh: Bool) -> WindowCaptureFrame { output.frame(refresh: refresh) }
}

final class WindowStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let window: UInt64?
    private let lock = NSLock()
    private var size: WindowCaptureSize?
    private var latest: Data?
    private var fresh = false
    private var failed = false
    private var waitingSince: ContinuousClock.Instant?

    init(window: UInt64? = nil) { self.window = window }

    func expect(_ size: WindowCaptureSize) {
        lock.withLock {
            self.size = size
            latest = nil
            fresh = false
            waitingSince = .now
        }
    }

    func clear() {
        lock.withLock {
            size = nil
            latest = nil
            fresh = false
            waitingSince = nil
        }
    }

    func frame(refresh: Bool) -> WindowCaptureFrame {
        lock.withLock {
            if failed || waitingSince.map({ $0.duration(to: .now) >= .seconds(2) }) == true { return .failed }
            guard let latest, fresh || refresh else { return .unchanged }
            fresh = false
            return .frame(latest)
        }
    }

    func receive(status: SCFrameStatus, size: WindowCaptureSize, pixels: () -> Data?) {
        guard status == .complete,
              lock.withLock({ self.size?.width == size.width && self.size?.height == size.height && !failed }),
              let data = pixels() else { return }
        lock.withLock {
            guard self.size?.width == size.width && self.size?.height == size.height, !failed else { return }
            latest = data
            fresh = true
            waitingSince = nil
        }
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
        let size = WindowCaptureSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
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
            return vImagePermuteChannels_ARGB8888(&source, &destination, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags))
        }
        return result == kvImageNoError ? data : nil
    }
}
