import AppKit

final class RemoteFrameInbox: @unchecked Sendable {
    struct Frame {
        let bytes: Data
        let width: Int
        let height: Int
    }

    private let lock = NSLock()
    private var latest: [UInt64: Frame] = [:]

    func append(window: UInt64, frame: Frame) -> Bool {
        lock.withLock {
            let shouldSchedule = latest.isEmpty
            if latest[window] != nil || latest.count < 8 { latest[window] = frame }
            return shouldSchedule
        }
    }

    func drain() -> [UInt64: Frame] {
        lock.withLock {
            defer { latest = [:] }
            return latest
        }
    }
}

struct WireID<Value: Codable>: Codable {
    let value: Value
}

struct RemoteInput: Codable, Equatable {
    struct Key: Codable, Equatable { let usage: UInt32; let pressed: Bool }
    struct Pointer: Codable, Equatable {
        let x: Double; let y: Double; let buttons: UInt32
        var clickCount: UInt32? = nil

        enum CodingKeys: String, CodingKey {
            case x, y, buttons
            case clickCount = "click_count"
        }

        func beginsPress(previous: UInt32) -> Bool { buttons & ~previous != 0 }
    }
    struct Scroll: Codable, Equatable { let dx: Double; let dy: Double }
    struct Event: Codable, Equatable {
        var key: Key?
        var pointer: Pointer?
        var scroll: Scroll?

        enum CodingKeys: String, CodingKey {
            case key = "Key", pointer = "Pointer", scroll = "Scroll"
        }
    }

    let window: WireID<UInt64>
    let modifiers: UInt32
    let event: Event

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        (flags.contains(.shift) ? 1 : 0) | (flags.contains(.control) ? 2 : 0) |
        (flags.contains(.option) ? 4 : 0) | (flags.contains(.command) ? 8 : 0)
    }

    static func flags(_ bits: UInt32) -> CGEventFlags {
        var flags: CGEventFlags = []
        if bits & 1 != 0 { flags.insert(.maskShift) }
        if bits & 2 != 0 { flags.insert(.maskControl) }
        if bits & 4 != 0 { flags.insert(.maskAlternate) }
        if bits & 8 != 0 { flags.insert(.maskCommand) }
        return flags
    }

    private static let keyboard: [UInt32: CGKeyCode] = {
        let letters: [CGKeyCode] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
        let digits: [CGKeyCode] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
        var map = Dictionary(uniqueKeysWithValues: (letters + digits).enumerated().map { (UInt32($0.offset + 4), $0.element) })
        let punctuationAndNavigation: [UInt32: CGKeyCode] = [
            0x28: 36, 0x29: 53, 0x2a: 51, 0x2b: 48, 0x2c: 49, 0x2d: 27, 0x2e: 24,
            0x2f: 33, 0x30: 30, 0x31: 42, 0x33: 41, 0x34: 39, 0x35: 50, 0x36: 43, 0x37: 47, 0x38: 44,
            0x4a: 115, 0x4b: 116, 0x4c: 117, 0x4d: 119, 0x4e: 121, 0x4f: 124, 0x50: 123, 0x51: 125, 0x52: 126
        ]
        map.merge(punctuationAndNavigation) { current, _ in current }
        return map
    }()
    private static let usages = Dictionary(uniqueKeysWithValues: keyboard.map { ($0.value, $0.key) })

    static func keyCode(for usage: UInt32) -> CGKeyCode? { keyboard[usage] }
    static func usage(for code: UInt16) -> UInt32? { usages[code] }
}

extension WireID: Equatable where Value: Equatable {}

struct RemoteFileDrop: Codable, Equatable {
    let window: WireID<UInt64>
    let paths: [String]
    let x: Double
    let y: Double

    static func normalizedPoint(_ point: CGPoint, in rect: CGRect) -> (x: Double, y: Double) {
        guard rect.width > 0, rect.height > 0 else { return (0.5, 0.5) }
        let x = min(1.0, max(0.0, Double((point.x - rect.minX) / rect.width)))
        let y = min(1.0, max(0.0, Double((rect.maxY - point.y) / rect.height)))
        return (x, y)
    }

    static func regularFilePaths(from urls: [URL]) -> [String] {
        urls.compactMap { url in
            guard url.isFileURL else { return nil }
            let standardized = url.standardizedFileURL
            let values = try? standardized.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { return nil }
            return standardized.path
        }
    }
}

struct RemoteSurface: Codable, Identifiable {
    struct Bounds: Codable { let width: Int; let height: Int }
    let window: WireID<UInt64>
    let app: WireID<String>?
    let title: String
    var bounds: Bounds?
    var id: UInt64 { window.value }
}

struct DetachedProxyWindows {
    private var surfaces: [UInt64: RemoteSurface] = [:]

    mutating func insert(_ surface: RemoteSurface) { surfaces[surface.id] = surface }
    mutating func remove(_ id: UInt64) { surfaces.removeValue(forKey: id) }
    mutating func resize(_ id: UInt64, bounds: RemoteSurface.Bounds) { surfaces[id]?.bounds = bounds }

    mutating func take(appID: String) -> [RemoteSurface] {
        let matches = surfaces.values.filter { $0.app?.value == appID }
        for surface in matches { remove(surface.id) }
        return matches
    }
}

@MainActor
final class RemoteWindow: NSWindowController, NSWindowDelegate {
    private let canvas: RemoteCanvas
    var didClose: (() -> Void)?
    var didSetMinimized: ((Bool) -> Void)?

    init(
        surface: RemoteSurface,
        deliver: @escaping (RemoteInput) -> Void,
        onDropFiles: ((RemoteFileDrop) -> Void)? = nil
    ) {
        let size = Self.contentSize(surface.bounds)
        canvas = RemoteCanvas(id: surface.id, deliver: deliver, onDropFiles: onDropFiles)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.title = surface.title
        window.contentView = canvas
        window.acceptsMouseMovedEvents = true
        window.center()
        window.makeFirstResponder(canvas)
    }

    required init?(coder: NSCoder) { nil }

    private static func contentSize(_ bounds: RemoteSurface.Bounds?) -> NSSize {
        NSSize(width: CGFloat(max(200, min(1000, bounds?.width ?? 640))),
               height: CGFloat(max(140, min(720, bounds?.height ?? 480))))
    }

    func resize(_ bounds: RemoteSurface.Bounds) { window?.setContentSize(Self.contentSize(bounds)) }

    func windowWillClose(_ notification: Notification) {
        didClose?()
    }

    func windowDidMiniaturize(_ notification: Notification) { didSetMinimized?(true) }
    func windowDidDeminiaturize(_ notification: Notification) { didSetMinimized?(false) }

    func display(_ data: Data, width: Int, height: Int) {
        guard width > 0, height > 0, width <= 4096, height <= 2160,
              data.count == width * height * 4,
              let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return }
        canvas.layer?.contents = image
    }
}

@MainActor
private final class RemoteCanvas: NSView {
    let id: UInt64
    let deliver: (RemoteInput) -> Void
    let onDropFiles: ((RemoteFileDrop) -> Void)?
    private var buttons: UInt32 = 0
    private var lastClick: TimeInterval = 0
    private var imageRect: CGRect {
        guard let image = layer?.contents,
              CFGetTypeID(image as CFTypeRef) == CGImage.typeID else { return bounds }
        let cgImage = unsafeDowncast(image as AnyObject, to: CGImage.self)
        let scale = min(bounds.width / CGFloat(cgImage.width), bounds.height / CGFloat(cgImage.height))
        let width = CGFloat(cgImage.width) * scale, height = CGFloat(cgImage.height) * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    init(
        id: UInt64,
        deliver: @escaping (RemoteInput) -> Void,
        onDropFiles: ((RemoteFileDrop) -> Void)? = nil
    ) {
        self.id = id
        self.deliver = deliver
        self.onDropFiles = onDropFiles
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func send(_ event: RemoteInput.Event, source: NSEvent) {
        deliver(RemoteInput(window: WireID(value: id), modifiers: RemoteInput.modifiers(source.modifierFlags), event: event))
    }

    private func key(_ event: NSEvent, pressed: Bool) {
        guard let usage = RemoteInput.usage(for: event.keyCode) else { return }
        send(.init(key: .init(usage: usage, pressed: pressed)), source: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command),
              let usage = RemoteInput.usage(for: event.keyCode),
              ![UInt32(0x2b), 0x14, 0x0b].contains(usage) else { return false }
        key(event, pressed: true)
        key(event, pressed: false)
        return true
    }

    override func keyDown(with event: NSEvent) { key(event, pressed: true) }
    override func keyUp(with event: NSEvent) { key(event, pressed: false) }

    private func move(_ event: NSEvent, clickCount: UInt32? = nil) {
        let point = convert(event.locationInWindow, from: nil)
        let rect = imageRect
        guard rect.width > 0, rect.height > 0 else { return }
        send(.init(pointer: .init(x: Double((point.x - rect.minX) / rect.width),
                                  y: Double((rect.maxY - point.y) / rect.height), buttons: buttons,
                                  clickCount: clickCount)), source: event)
    }

    override func mouseDown(with event: NSEvent) { buttons |= 1; move(event, clickCount: UInt32(clamping: event.clickCount)) }
    override func mouseUp(with event: NSEvent) { buttons &= ~1; move(event, clickCount: UInt32(clamping: event.clickCount)) }
    override func rightMouseDown(with event: NSEvent) { buttons |= 2; move(event, clickCount: UInt32(clamping: event.clickCount)) }
    override func rightMouseUp(with event: NSEvent) { buttons &= ~2; move(event, clickCount: UInt32(clamping: event.clickCount)) }
    override func mouseDragged(with event: NSEvent) { move(event) }
    override func rightMouseDragged(with event: NSEvent) { move(event) }
    override func mouseMoved(with event: NSEvent) { if event.timestamp - lastClick > 0.04 { lastClick = event.timestamp; move(event) } }
    override func scrollWheel(with event: NSEvent) {
        move(event)
        send(.init(scroll: .init(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY)), source: event)
    }

    private func droppedFilePaths(from sender: NSDraggingInfo) -> [String] {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        return RemoteFileDrop.regularFilePaths(from: urls)
    }

    private func setDropHighlight(_ highlighted: Bool) {
        layer?.borderWidth = highlighted ? 3 : 0
        layer?.borderColor = highlighted ? NSColor.controlAccentColor.cgColor : nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard onDropFiles != nil, !droppedFilePaths(from: sender).isEmpty else { return [] }
        setDropHighlight(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard onDropFiles != nil, !droppedFilePaths(from: sender).isEmpty else { return [] }
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropHighlight(false)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        setDropHighlight(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropHighlight(false)
        guard let onDropFiles else { return false }
        let paths = droppedFilePaths(from: sender)
        guard !paths.isEmpty else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        let normalized = RemoteFileDrop.normalizedPoint(point, in: imageRect)
        onDropFiles(RemoteFileDrop(window: WireID(value: id), paths: paths, x: normalized.x, y: normalized.y))
        return true
    }
}
