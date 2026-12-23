import AppKit
import ImageIO
import ScreenCaptureKit
import Accelerate

// A fixed-size, already blurred image. Neither file paths nor embedded metadata
// leave the host, and the receiver never has to decode a remote image file.
enum WallpaperPreview {
    static let width = 32, height = 20
    static let byteCount = width * height * 4

    struct Desktop: Equatable, Sendable {
        let display: CGDirectDisplayID
        let url: URL?
    }

    @MainActor static func desktop(excluding virtualBounds: CGRect?) -> Desktop? {
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  CGDisplayBounds(id) != virtualBounds else { continue }
            return Desktop(display: id, url: NSWorkspace.shared.desktopImageURL(for: screen))
        }
        return nil
    }

    // Only an Apple wallpaper process covering this display is eligible.
    // Never fall back to a screen, Finder, Dock, or a user application.
    static func isWallpaper(bundle: String?, layer: Int, frame: CGRect, display: CGRect) -> Bool {
        let level = Int(CGWindowLevelForKey(.desktopWindow))
        return bundle == "com.apple.wallpaper.agent" && (level - 2...level).contains(layer)
            && !display.isEmpty && frame.insetBy(dx: -1, dy: -1).contains(display)
            && display.insetBy(dx: -1, dy: -1).contains(frame)
    }

    static func current(_ desktop: Desktop) async -> Data? {
        if let url = desktop.url, let result = load(url) { return result }
        // Animated and generated wallpapers may have no readable image URL.
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == desktop.display }),
              let window = content.windows.first(where: {
                  isWallpaper(bundle: $0.owningApplication?.bundleIdentifier, layer: $0.windowLayer,
                              frame: $0.frame, display: display.frame)
              }),
              let pid = window.owningApplication?.processID,
              NSRunningApplication(processIdentifier: pid)?.bundleURL?.path.hasPrefix("/System/Library/") == true,
              !Task.isCancelled else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = 96
        config.height = 60
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              !Task.isCancelled else { return nil }
        return blur(image)
    }

    static func load(_ url: URL) -> Data? {
        guard url.isFileURL else { return nil }
        var sourceURL = url
        if url.pathExtension == "madesktop" {
            // Only use the OS-provided thumbnail of an Apple wallpaper descriptor.
            guard url.deletingLastPathComponent().path == "/System/Library/Desktop Pictures" else { return nil }
            sourceURL = url.deletingLastPathComponent().appendingPathComponent(".thumbnails")
                .appendingPathComponent(url.deletingPathExtension().lastPathComponent).appendingPathExtension("heic")
        }
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 96
              ] as CFDictionary) else { return nil }
        return blur(image)
    }

    static func blur(_ image: CGImage) -> Data? {
        let stride = width * 4
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 0.3, alpha: 1)
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        var src = vImage_Buffer(data: pixels, height: UInt(height), width: UInt(width), rowBytes: stride)
        var result = Data(count: byteCount)
        let ok = result.withUnsafeMutableBytes { bytes -> Bool in
            var dst = vImage_Buffer(data: bytes.baseAddress, height: UInt(height), width: UInt(width), rowBytes: stride)
            for _ in 0..<3 {
                guard vImageBoxConvolve_ARGB8888(&src, &dst, nil, 0, 0, 5, 5, nil,
                                               vImage_Flags(kvImageEdgeExtend)) == kvImageNoError else { return false }
                swap(&src, &dst)
            }
            return true
        }
        return ok ? result : nil
    }

    static func decode(_ payload: Any?) -> Data? {
        guard let values = payload as? [NSNumber], values.count == byteCount,
              values.allSatisfy({ $0.doubleValue == Double($0.uint8Value) }) else { return nil }
        return Data(values.map(\.uint8Value))
    }

    static func image(_ bytes: Data?) -> CGImage? {
        guard let bytes, bytes.count == byteCount, let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
