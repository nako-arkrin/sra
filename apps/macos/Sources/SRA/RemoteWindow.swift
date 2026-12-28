import AVFoundation
import AppKit
import CoreMedia
import OSLog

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
    struct TextInsert: Codable, Equatable {
        let text: String
        let macKeyCode: UInt16?

        enum CodingKeys: String, CodingKey {
            case text
            case macKeyCode = "mac_key_code"
        }
    }
    struct Event: Codable, Equatable {
        var key: Key?
        var pointer: Pointer?
        var scroll: Scroll?
        var text: String?
        var textInsert: TextInsert?
        var menuAction: String?

        enum CodingKeys: String, CodingKey {
            case key = "Key", pointer = "Pointer", scroll = "Scroll", text = "Text", textInsert = "TextInsert", menuAction = "MenuAction"
        }

        var requiresWindowContext: Bool { text != nil || textInsert != nil || menuAction != nil }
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
    struct Bounds: Codable {
        var x: Int? = nil
        var y: Int? = nil
        let width: Int
        let height: Int
    }
    let window: WireID<UInt64>
    let app: WireID<String>?
    let title: String
    var bounds: Bounds?
    var instance: WireID<UInt64>? = nil
    var parent: WireID<UInt64>? = nil
    var canQuit: Bool? = nil
    var id: UInt64 { window.value }
    var isRemoteDesktop: Bool { app?.value == RemoteApp.remoteDesktopID }

    enum CodingKeys: String, CodingKey {
        case window, app, title, bounds, instance, parent
        case canQuit = "can_quit"
    }
}

private final class FloatingPopoverWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct DetachedProxyWindows {
    private var surfaces: [UInt64: RemoteSurface] = [:]

    mutating func insert(_ surface: RemoteSurface) { surfaces[surface.id] = surface }
    mutating func update(_ surface: RemoteSurface) {
        _ = refreshIfMatching(surface)
    }
    mutating func refreshIfMatching(_ surface: RemoteSurface) -> Bool {
        guard let previous = surfaces[surface.id], previous.app?.value == surface.app?.value,
              previous.instance?.value == surface.instance?.value else {
            remove(surface.id)
            return false
        }
        insert(surface)
        return true
    }
    mutating func retain(ids: Set<UInt64>) { surfaces = surfaces.filter { ids.contains($0.key) } }
    mutating func remove(_ id: UInt64) { surfaces.removeValue(forKey: id) }
    mutating func resize(_ id: UInt64, bounds: RemoteSurface.Bounds) { surfaces[id]?.bounds = bounds }

    mutating func take(appID: String, instance: UInt64? = nil) -> [RemoteSurface] {
        let matches = surfaces.values.filter { $0.app?.value == appID && (instance == nil || $0.instance?.value == instance) }
        for surface in matches { remove(surface.id) }
        return matches
    }
}

@MainActor
final class RemoteWindow: NSWindowController, NSWindowDelegate {
    private struct LiveResize {
        let clientSize: NSSize
        let hostSize: NSSize
        let scale: CGFloat
    }

    private let canvas: RemoteCanvas
    private let hostDisplayName: String
    private let isRemoteDesktop: Bool
    private var desktopScrollView: NSScrollView?
    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
    private var screenSharingToolbar: ScreenSharingToolbarController?
    #endif
    private var desktopZoomToFit = true
    private var desktopZoomScale: CGFloat = 1.0
    private var entryFrame: NSRect?
    private var entryGravity: CALayerContentsGravity?
    private(set) var surface: RemoteSurface
    private let isFloatingChild: Bool
    private let requestResize: ((RemoteSurface.Bounds, UInt64) -> Void)?
    private var hostContentSize: NSSize
    private var displayScale: CGFloat = 1
    private var resizeRequestID: UInt64 = 0
    private var pendingResize: (id: UInt64, viewport: NSSize)?
    private var resizeViewport: NSSize?
    private var appliedSize: NSSize = .zero
    private var externalResize: Task<Void, Never>?
    private var resizeTimeout: Task<Void, Never>?
    private var aspectCheck: Task<Void, Never>?
    private var lastFrameSize: CGSize?
    private var correctedContentSize: CGSize?
    private var liveResizeStart: LiveResize?
    private var lastResizeRequest: ContinuousClock.Instant?
    private var pendingImage: CGImage?
    private var blankFrameTask: Task<Void, Never>?
    private var blankFrame: CGImage?
    var firstFrameReady: (() -> Void)?
    var didClose: (() -> Void)?
    var requestClose: (() -> Void)?
    var didSetMinimized: ((Bool) -> Void)?
    var didBecomeKey: (() -> Void)?
    var requestTextContext: ((String) -> Void)? {
        didSet { canvas.requestTextContext = requestTextContext }
    }
    var requestResync: (() -> Void)? {
        didSet { canvas.requestResync = requestResync }
    }
    var onBeforePaste: (() -> Void)? {
        didSet { canvas.onBeforePaste = onBeforePaste }
    }

    init(
        surface: RemoteSurface,
        wallpaper: Data? = nil,
        hostName: String = "", hostModel: String? = nil, appName: String = "", animateEntry: Bool = false,
        deliver: @escaping (RemoteInput) -> Void,
        onDropFiles: ((RemoteFileDrop) -> Void)? = nil,
        localIME: Bool = false,
        requestResize: ((RemoteSurface.Bounds, UInt64) -> Void)? = nil
    ) {
        self.surface = surface
        self.hostDisplayName = hostName
        let isChild = surface.parent != nil
        self.isFloatingChild = isChild
        let isDesktop = !isChild && surface.isRemoteDesktop
        self.isRemoteDesktop = isDesktop
        let size = isChild
            ? NSSize(width: CGFloat(max(42, surface.bounds?.width ?? 240)),
                     height: CGFloat(max(22, surface.bounds?.height ?? 160)))
            : Self.contentSize(surface.bounds, synchronized: isDesktop || requestResize != nil)
        self.requestResize = isChild ? nil : requestResize
        hostContentSize = size
        canvas = RemoteCanvas(id: surface.id, localIME: localIME, waitingForFrame: true,
                              showsConnectionUI: !isChild, wallpaper: wallpaper,
                              hostName: hostName, hostModel: hostModel, appName: appName, animateEntry: animateEntry,
                              onDropFiles: onDropFiles, deliver: deliver)
        let style: NSWindow.StyleMask
        if isChild {
            style = [.borderless]
        } else if isDesktop {
            style = [.titled, .closable, .resizable, .miniaturizable]
        } else {
            style = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        }
        let screen = (isChild || (!isDesktop && requestResize == nil)) ? nil : NSScreen.main ?? NSScreen.screens.first
        let initialSize: NSSize
        if let screen {
            let maxBounds = isDesktop
                ? NSRect(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY,
                         width: floor(screen.visibleFrame.width * 0.88),
                         height: floor(screen.visibleFrame.height * 0.88))
                : screen.visibleFrame
            let available = NSWindow.contentRect(forFrameRect: maxBounds, styleMask: style).size
            initialSize = Self.fit(size, within: available).size
        } else {
            initialSize = size
        }
        let window: NSWindow = isChild
            ? FloatingPopoverWindow(contentRect: NSRect(origin: .zero, size: initialSize),
                                    styleMask: style, backing: .buffered, defer: false)
            : NSWindow(contentRect: NSRect(origin: .zero, size: initialSize),
                       styleMask: style, backing: .buffered, defer: false, screen: screen)
        super.init(window: window)
        window.delegate = self
        window.title = isDesktop && !hostName.isEmpty ? hostName : surface.title
        if isDesktop {
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = NSColor(white: 0.08, alpha: 1)
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.minSize = NSSize(width: 640, height: 420)
            canvas.layer?.backgroundColor = NSColor(white: 0.08, alpha: 1).cgColor
            canvas.capturesSystemShortcuts = true
            canvas.displayVideoImmediately = true
            canvas.onPointerLockChanged = { [weak self] locked in
                #if DEBUG || SRA_EXPERIMENTAL_TRIAL
                self?.screenSharingToolbar?.setPointerLockedState(locked)
                #endif
            }

            let scroll = NSScrollView(frame: NSRect(origin: .zero, size: initialSize))
            scroll.drawsBackground = true
            scroll.backgroundColor = NSColor(white: 0.08, alpha: 1)
            scroll.borderType = .noBorder
            scroll.autohidesScrollers = true
            canvas.frame = NSRect(origin: .zero, size: initialSize)
            canvas.autoresizingMask = [.width, .height]
            scroll.documentView = canvas
            desktopScrollView = scroll
            window.contentView = scroll

            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            let toolbarController = ScreenSharingToolbarController { [weak self] action in
                self?.handleScreenSharingToolbarAction(action)
            }
            screenSharingToolbar = toolbarController
            window.toolbarStyle = .unified
            window.toolbar = toolbarController.toolbar
            #endif
        } else {
            window.contentView = canvas
        }
        if isChild {
            // Keep child popovers at normal level; `addChildWindow(..., ordered: .above)` keeps them above the parent
            // without elevating them above the macOS IME candidate window or other applications.
            window.level = .normal
            window.hasShadow = true
            window.hidesOnDeactivate = true
            window.isOpaque = false
            window.backgroundColor = .clear
            canvas.layer?.backgroundColor = NSColor.clear.cgColor
            // The captured alpha already describes the actual shape, including
            // unequal corner radii, square edges and popover arrows.
            window.animationBehavior = .none
        } else if !isDesktop {
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }
            let controls = RemoteWindowControls { [weak self] in
                guard let self, let window = self.window, self.windowShouldClose(window) else { return }
                window.close()
            }
            controls.translatesAutoresizingMaskIntoConstraints = false
            canvas.addSubview(controls, positioned: .below, relativeTo: canvas.compositionView)
            NSLayoutConstraint.activate([
                controls.topAnchor.constraint(equalTo: canvas.topAnchor),
                controls.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
                controls.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
                controls.heightAnchor.constraint(equalToConstant: 46)
            ])
        }
        window.acceptsMouseMovedEvents = true
        if !isChild {
            window.center()
        }
        if self.requestResize != nil && !isDesktop {
            canvas.layer?.masksToBounds = true
            applyHostSize()
        } else if isDesktop {
            canvas.layer?.masksToBounds = true
            updateDesktopViewportLayout()
        }
        window.makeFirstResponder(canvas)
        if animateEntry, !isChild, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           window.frame.width >= 200, window.frame.height >= 140 {
            entryFrame = window.frame
            entryGravity = canvas.layer?.contentsGravity
            canvas.layer?.contentsGravity = .resizeAspect
            window.setFrame(FirstWindowTransition.loadingFrame(for: window.frame), display: false)
        }
    }

    private func finishEntry() {
        guard let initial = entryFrame, let window else { return }
        entryFrame = nil
        let gravity = entryGravity
        let current = window.frame
        let target = initial.offsetBy(dx: current.midX - initial.midX, dy: current.midY - initial.midY)
        guard window.isVisible, !window.inLiveResize, !window.styleMask.contains(.fullScreen),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            if !window.inLiveResize && !window.styleMask.contains(.fullScreen) {
                window.setFrame(target, display: true)
            }
            restoreEntryGravity(gravity)
            return
        }
        // Programmatic frame animation never enters the live-resize path; no
        // intermediate sizes are requested from the host or its encoder.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.46
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.24, 0.02, 0.18, 1)
            window.animator().setFrame(target, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor in self?.restoreEntryGravity(gravity) }
        }
    }

    private func restoreEntryGravity(_ gravity: CALayerContentsGravity?) {
        guard let gravity, entryGravity == gravity else { return }
        entryGravity = nil
        canvas.layer?.contentsGravity = gravity
        canvas.updateVideoLayerFrame()
    }

    required init?(coder: NSCoder) { nil }

    private static func contentSize(_ bounds: RemoteSurface.Bounds?, synchronized: Bool) -> NSSize {
        if synchronized {
            return NSSize(width: max(1, bounds?.width ?? 640), height: max(1, bounds?.height ?? 480))
        }
        let original = NSSize(width: max(1, bounds?.width ?? 640), height: max(1, bounds?.height ?? 480))
        return fit(original, within: NSSize(width: 1000, height: 720)).size
    }

    func resize(_ bounds: RemoteSurface.Bounds, requestID: UInt64? = nil,
                updatedSurface: RemoteSurface? = nil, localIME: Bool? = nil) {
        if let requestID, requestID != 0 {
            guard let pendingResize, pendingResize.id == requestID else { return }
            resizeTimeout?.cancel()
            resizeViewport = pendingResize.viewport
            self.pendingResize = nil
        } else {
            resizeViewport = nil
        }
        if let updatedSurface {
            surface = updatedSurface
            if !isRemoteDesktop { window?.title = updatedSurface.title }
        }
        if let localIME { canvas.localIME = localIME }
        correctedContentSize = nil
        aspectCheck?.cancel()
        surface.bounds = RemoteSurface.Bounds(
            x: bounds.x ?? surface.bounds?.x,
            y: bounds.y ?? surface.bounds?.y,
            width: bounds.width,
            height: bounds.height
        )
        hostContentSize = Self.contentSize(surface.bounds, synchronized: isRemoteDesktop || isFloatingChild || requestResize != nil)
        if isRemoteDesktop {
            updateDesktopViewportLayout()
        } else {
            applyHostSize()
            checkFrameAspect()
        }
        if let pendingImage { display(pendingImage) }
    }

    func updateSurface(_ surface: RemoteSurface, localIME: Bool) {
        if !isRemoteDesktop {
            window?.title = surface.title
        } else if !hostDisplayName.isEmpty {
            window?.title = hostDisplayName
        }
        if let bounds = surface.bounds,
           bounds.width != self.surface.bounds?.width || bounds.height != self.surface.bounds?.height {
            resize(bounds)
        }
        self.surface = surface
        canvas.localIME = localIME
    }

    func setReconnecting(_ reconnecting: Bool) {
        if reconnecting {
            cancelSizeChecks()
            cancelVideoRetry()
            if isFloatingChild {
                hideChild()
                canvas.setWaitingForFrame(true)
            }
            liveResizeStart = nil
            lastResizeRequest = nil
            pendingResize = nil
            pendingImage = nil
            if requestResize != nil { applyHostSize() }
            updateLatency(nil)
            videoMeter = VideoFlowMeter()
            lastMetrics = nil
            qualityMeter = VideoQualityMeter()
            canvas.caret = nil
            canvas.editableText = false
        }
        canvas.reconnecting = reconnecting
        if !reconnecting, window?.isKeyWindow == true { canvas.refreshTextContext() }
    }

    private static func fit(_ size: NSSize, within available: NSSize) -> (size: NSSize, scale: CGFloat) {
        let scale = min(1, max(1, available.width) / size.width, max(1, available.height) / size.height)
        return (NSSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale))), scale)
    }

    private func applyHostSize() {
        if isRemoteDesktop {
            updateDesktopViewportLayout()
            return
        }
        guard liveResizeStart == nil, let window, !window.styleMask.contains(.fullScreen) else { return }
        externalResize?.cancel()
        entryFrame = nil
        restoreEntryGravity(entryGravity)
        guard requestResize != nil else {
            window.setContentSize(hostContentSize)
            return
        }
        let visible = (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        let available = visible.map { window.contentRect(forFrameRect: $0).size }
            ?? resizeViewport ?? hostContentSize
        let viewport = resizeViewport.map {
            NSSize(width: min($0.width, available.width), height: min($0.height, available.height))
        }
        // The dragged viewport is an upper bound. Apps may reject or clamp
        // either dimension, so fitting the picture alone would leave gutters.
        let (size, scale) = Self.fit(correctedContentSize ?? hostContentSize, within: viewport ?? available)
        appliedSize = size
        displayScale = scale
        canvas.layer?.contentsGravity = scale == 1 && correctedContentSize == nil ? .topLeft : .resizeAspect
        canvas.updateVideoLayerFrame()
        guard let visible else {
            window.setContentSize(size)
            canvas.updateCaretAnchor()
            return
        }
        let frameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        let previous = window.frame
        let frame = NSRect(x: max(visible.minX, min(previous.minX, visible.maxX - frameSize.width)),
                           y: max(visible.minY, min(previous.maxY, visible.maxY) - frameSize.height),
                           width: frameSize.width, height: frameSize.height)
        if frame != previous { window.setFrame(frame, display: true) }
        canvas.updateCaretAnchor()
    }

    private func cancelSizeChecks() {
        resizeTimeout?.cancel()
        externalResize?.cancel()
        aspectCheck?.cancel()
        lastFrameSize = nil
        correctedContentSize = nil
    }

    func windowWillClose(_ notification: Notification) {
        canvas.setPointerLocked(false)
        cancelSizeChecks()
        cancelVideoRetry()
        cancelBlankFrame()
        firstFrameReady = nil
        didClose?()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let requestClose else { return true }
        requestClose()
        return false
    }

    func windowDidMiniaturize(_ notification: Notification) { didSetMinimized?(true) }
    func windowDidDeminiaturize(_ notification: Notification) { didSetMinimized?(false) }
    func windowDidBecomeKey(_ notification: Notification) {
        didBecomeKey?()
        canvas.refreshTextContext()
    }
    func windowDidResignKey(_ notification: Notification) {
        canvas.setPointerLocked(false)
        canvas.discardHeldKeys()
        canvas.cancelComposition()
    }
    func windowDidMove(_ notification: Notification) { canvas.updateCaretAnchor() }
    func windowDidChangeScreen(_ notification: Notification) {
        // AppKit can assign the screen when ordering the loading window in.
        if requestResize != nil, entryFrame == nil { applyHostSize() }
    }
    func windowWillStartLiveResize(_ notification: Notification) {
        externalResize?.cancel()
        aspectCheck?.cancel()
        entryFrame = nil
        restoreEntryGravity(entryGravity)
        guard requestResize != nil, canvas.acceptsRemoteInteraction else { return }
        liveResizeStart = LiveResize(clientSize: canvas.bounds.size, hostSize: hostContentSize, scale: displayScale)
        lastResizeRequest = nil
    }

    func windowDidResize(_ notification: Notification) {
        canvas.updateCaretAnchor()
        if isRemoteDesktop {
            updateDesktopViewportLayout()
            scheduleDesktopDynamicResize()
            return
        }
        if liveResizeStart == nil {
            // Native zoom and tiling may not send live-resize notifications.
            // Never echo an acknowledged or animated programmatic resize.
            externalResize?.cancel()
            let size = canvas.bounds.size
            guard requestResize != nil, canvas.acceptsRemoteInteraction,
                  entryFrame == nil, entryGravity == nil, appliedSize.width > 0,
                  size != appliedSize, size != pendingResize?.viewport,
                  window?.styleMask.contains(.fullScreen) == false else { return }
            externalResize = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
                guard let self, self.canvas.bounds.size == size, self.liveResizeStart == nil,
                      self.canvas.acceptsRemoteInteraction, self.appliedSize != size else { return }
                self.sendResize(from: LiveResize(clientSize: self.appliedSize, hostSize: self.hostContentSize,
                                                 scale: self.displayScale))
            }
            return
        }
        guard let start = liveResizeStart, canvas.bounds.size != start.clientSize || lastResizeRequest != nil,
              lastResizeRequest.map({ $0.duration(to: .now) >= .milliseconds(100) }) ?? true else { return }
        sendResize(from: start)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        if isRemoteDesktop {
            liveResizeStart = nil
            lastResizeRequest = nil
            updateDesktopViewportLayout()
            sendDesktopDynamicResizeNow()
            return
        }
        guard let start = liveResizeStart else { return }
        liveResizeStart = nil
        if canvas.bounds.size != start.clientSize || lastResizeRequest != nil {
            sendResize(from: start)
        } else {
            applyHostSize()
            checkFrameAspect()
        }
        lastResizeRequest = nil
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard isRemoteDesktop else { return }
        updateDesktopViewportLayout()
        sendDesktopDynamicResizeNow()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard isRemoteDesktop else { return }
        updateDesktopViewportLayout()
        sendDesktopDynamicResizeNow()
    }

    private var isDesktopDynamicResolutionActive: Bool {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        guard isRemoteDesktop, requestResize != nil, desktopZoomToFit,
              !canvas.observeOnly, canvas.acceptsRemoteInteraction,
              let toolbar = screenSharingToolbar else { return false }
        return toolbar.isVirtualDisplay && toolbar.isDynamicResolution
        #else
        return false
        #endif
    }

    private func updateDesktopViewportLayout() {
        guard isRemoteDesktop, let scroll = desktopScrollView else { return }
        let viewport = scroll.contentView.bounds.size
        appliedSize = viewport
        if desktopZoomToFit {
            scroll.hasHorizontalScroller = false
            scroll.hasVerticalScroller = false
            canvas.autoresizingMask = [.width, .height]
            if canvas.frame.size != viewport || canvas.frame.origin != .zero {
                canvas.frame = NSRect(origin: .zero, size: viewport)
            }
            canvas.layer?.contentsGravity = .resizeAspect
        } else {
            let scaledW = max(320, (hostContentSize.width * desktopZoomScale).rounded())
            let scaledH = max(240, (hostContentSize.height * desktopZoomScale).rounded())
            scroll.hasHorizontalScroller = scaledW > viewport.width + 1
            scroll.hasVerticalScroller = scaledH > viewport.height + 1
            canvas.autoresizingMask = []
            let docW = max(viewport.width, scaledW)
            let docH = max(viewport.height, scaledH)
            canvas.frame = NSRect(x: 0, y: 0, width: docW, height: docH)
            canvas.layer?.contentsGravity = .resizeAspect
        }
        canvas.updateVideoLayerFrame()
        canvas.updateCaretAnchor()
    }

    private func scheduleDesktopDynamicResize() {
        externalResize?.cancel()
        guard isDesktopDynamicResolutionActive else { return }
        if liveResizeStart != nil {
            if lastResizeRequest.map({ $0.duration(to: .now) >= .milliseconds(160) }) ?? true {
                sendDesktopDynamicResizeNow()
            }
            return
        }
        let targetSize = desktopScrollView?.contentView.bounds.size ?? canvas.bounds.size
        externalResize = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            guard let self, self.isDesktopDynamicResolutionActive else { return }
            let current = self.desktopScrollView?.contentView.bounds.size ?? self.canvas.bounds.size
            guard current == targetSize else { return }
            self.sendDesktopDynamicResizeNow()
        }
    }

    private func sendDesktopDynamicResizeNow() {
        guard isDesktopDynamicResolutionActive, let requestResize else { return }
        let viewport = desktopScrollView?.contentView.bounds.size ?? canvas.bounds.size
        guard viewport.width >= 320, viewport.height >= 240 else { return }
        let reqW = max(640, Int(viewport.width.rounded()))
        let reqH = max(480, Int(viewport.height.rounded()))
        guard abs(reqW - Int(hostContentSize.width)) > 2 || abs(reqH - Int(hostContentSize.height)) > 2 else { return }
        lastResizeRequest = .now
        resizeRequestID += 1
        pendingResize = (resizeRequestID, viewport)
        resizeTimeout?.cancel()
        resizeTimeout = Task { @MainActor [weak self, id = resizeRequestID] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.pendingResize?.id == id else { return }
            self.pendingResize = nil
        }
        requestResize(.init(width: reqW, height: reqH), resizeRequestID)
    }

    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
    private func handleScreenSharingToolbarAction(_ action: ScreenSharingToolbarController.Action) {
        switch action {
        case .setControlling(let controlling):
            canvas.observeOnly = !controlling
            if !controlling {
                canvas.setPointerLocked(false)
            } else {
                sendDesktopDynamicResizeNow()
            }
        case .toggleDynamicResolution:
            canvas.deliver(RemoteInput(window: WireID(value: surface.id), modifiers: 0,
                                       event: .init(menuAction: "sra.desktop.dynamic_resolution")))
            requestTextContext?("desktop-toolbar")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                self?.sendDesktopDynamicResizeNow()
            }
        case .selectDisplay(let actionID):
            canvas.deliver(RemoteInput(window: WireID(value: surface.id), modifiers: 0,
                                       event: .init(menuAction: actionID)))
            requestTextContext?("desktop-display")
            if actionID == "sra.desktop.display:virtual" {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(120))
                    self?.sendDesktopDynamicResizeNow()
                }
            }
        case .systemAction(let actionID):
            guard !canvas.observeOnly else { return }
            canvas.deliver(RemoteInput(window: WireID(value: surface.id), modifiers: 0,
                                       event: .init(menuAction: actionID)))
        case .gatherWindows:
            guard !canvas.observeOnly else { return }
            canvas.deliver(RemoteInput(window: WireID(value: surface.id), modifiers: 0,
                                       event: .init(menuAction: "sra.desktop.action:gather_windows")))
        case .togglePointerLock(let locked):
            guard !canvas.observeOnly else {
                canvas.setPointerLocked(false)
                return
            }
            canvas.setPointerLocked(locked)
        case .zoomOut:
            desktopZoomToFit = false
            desktopZoomScale = max(0.5, (desktopZoomScale / 1.25 * 100).rounded() / 100)
            screenSharingToolbar?.setZoomToFitState(false)
            updateDesktopViewportLayout()
        case .actualSize:
            desktopZoomToFit = false
            desktopZoomScale = 1.0
            screenSharingToolbar?.setZoomToFitState(false)
            updateDesktopViewportLayout()
        case .zoomIn:
            desktopZoomToFit = false
            desktopZoomScale = min(3.0, (desktopZoomScale * 1.25 * 100).rounded() / 100)
            screenSharingToolbar?.setZoomToFitState(false)
            updateDesktopViewportLayout()
        case .zoomToFit:
            desktopZoomToFit = true
            desktopZoomScale = 1.0
            screenSharingToolbar?.setZoomToFitState(true)
            updateDesktopViewportLayout()
            sendDesktopDynamicResizeNow()
        case .toggleRemoteKeyboard(let enabled):
            canvas.capturesSystemShortcuts = enabled
        case .syncClipboard:
            onBeforePaste?()
        }
    }
    #endif

    private func sendResize(from start: LiveResize) {
        guard let requestResize else { return }
        lastResizeRequest = .now
        let size = canvas.bounds.size
        let width = start.hostSize.width + (size.width - start.clientSize.width) / start.scale
        let height = start.hostSize.height + (size.height - start.clientSize.height) / start.scale
        resizeRequestID += 1
        pendingResize = (resizeRequestID, size)
        resizeTimeout?.cancel()
        resizeTimeout = Task { @MainActor [weak self, id = resizeRequestID] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.pendingResize?.id == id else { return }
            self.pendingResize = nil
            self.applyHostSize()
            self.checkFrameAspect()
        }
        requestResize(.init(width: max(1, Int(width.rounded())), height: max(1, Int(height.rounded()))), resizeRequestID)
    }

    func hideChild() {
        guard isFloatingChild, let window else { return }
        cancelBlankFrame()
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    @discardableResult
    func presentChildIfReady(on parent: RemoteWindow) -> Bool {
        guard isFloatingChild, surface.parent?.value == parent.surface.id,
              acceptsRemoteInteraction, parent.acceptsRemoteInteraction,
              let window, let parentWindow = parent.window, parentWindow.isVisible,
              !parentWindow.isMiniaturized, window.parent !== parentWindow else { return false }
        positionRelative(to: parent)
        window.level = parentWindow.level
        window.parent?.removeChildWindow(window)
        parentWindow.addChildWindow(window, ordered: .above)
        window.orderFront(nil)
        window.invalidateShadow()
        return true
    }

    func positionRelative(to parent: RemoteWindow) {
        guard isFloatingChild,
              let window,
              let parentWindow = parent.window,
              let parentBounds = parent.surface.bounds,
              let childBounds = surface.bounds,
              let parentX = parentBounds.x, let parentY = parentBounds.y,
              let childX = childBounds.x, let childY = childBounds.y else { return }
        // Match the rendered pixels even when the remote picture is letterboxed.
        let parentFrame = parentWindow.convertToScreen(parent.canvas.convert(parent.canvas.imageRect, to: nil))
        guard !parentFrame.isEmpty else { return }
        let scaleX = parentBounds.width > 0 ? parentFrame.width / CGFloat(parentBounds.width) : 1
        let scaleY = parentBounds.height > 0 ? parentFrame.height / CGFloat(parentBounds.height) : 1
        let width = CGFloat(childBounds.width) * scaleX
        let height = CGFloat(childBounds.height) * scaleY
        let dx = CGFloat(childX - parentX) * scaleX
        let dy = CGFloat(childY - parentY) * scaleY
        // Convert Host top-left Y offset to AppKit bottom-left Y coordinate and clamp inside visible screen bounds.
        let rawX = parentFrame.minX + dx
        let rawY = parentFrame.maxY - dy - height
        let anchorCenter = NSPoint(x: parentFrame.midX, y: parentFrame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchorCenter) })
            ?? parentWindow.screen ?? window.screen ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let clampedW = min(width, max(50, visible.width - 12))
            let clampedH = min(height, max(22, visible.height - 12))
            let clampedX = min(max(rawX, visible.minX + 6), max(visible.minX + 6, visible.maxX - clampedW - 6))
            let clampedY = min(max(rawY, visible.minY + 6), max(visible.minY + 6, visible.maxY - clampedH - 6))
            window.setFrame(NSRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH), display: true)
        } else {
            window.setFrame(NSRect(x: rawX, y: rawY, width: width, height: height), display: true)
        }
        window.invalidateShadow()
    }

    func updateContext(_ context: RemoteWindowContext) {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        if isRemoteDesktop {
            screenSharingToolbar?.applyContextMenus(context.menus)
            if let viewMenu = context.menus.first(where: { $0.id == "sra.desktop.menu.view" }),
               let cursorItem = viewMenu.children.first(where: { $0.id.hasPrefix("sra.desktop.cursor:") }) {
                let kind = String(cursorItem.id.dropFirst("sra.desktop.cursor:".count))
                canvas.applyRemoteCursor(kind)
            }
        }
        #endif
        canvas.caret = context.caret
        canvas.applyTextContext(editable: context.editableText == true, requestID: context.requestID)
    }
    func showInterruption(retry: @escaping () -> Void) {
        setReconnecting(true)
        guard !isFloatingChild else { return }
        canvas.indicator.showInterruption(retry: retry)
    }

    func showFrameFailure(retry: @escaping () -> Void) {
        guard !isFloatingChild, canvas.isWaitingForFrame, !canvas.reconnecting else { return }
        canvas.indicator.fail(String(localized: "No picture received. Check Screen Recording permission on the remote Mac."), retry: retry)
    }

    func updateWallpaper(_ bytes: Data) {
        guard !isFloatingChild else { return }
        canvas.indicator.updateWallpaper(bytes)
    }

    func setInputPaused(_ paused: Bool) { canvas.inputPaused = paused }

    var reportFlow: ((FrameFlow) -> Void)? {
        didSet { canvas.reportFlow = reportFlow }
    }
    var videoMeter = VideoFlowMeter()
    private var lastMetrics: (at: UInt64, frames: Int, dropped: Int)?
    func reportVideoFlow(_ report: FrameFlow) {
        var flow = report
        flow.desktop = isRemoteDesktop
        guard #available(macOS 14.4, *) else { reportFlow?(flow); return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let metrics = await canvas.renderer.videoPerformanceMetrics {
                let now = DispatchTime.now().uptimeNanoseconds
                let frames = metrics.totalNumberOfFrames
                let dropped = metrics.numberOfDroppedFrames
                if let lastMetrics, now > lastMetrics.at, now - lastMetrics.at < 8_000_000_000,
                   frames >= lastMetrics.frames, dropped >= lastMetrics.dropped {
                    let drops = dropped - lastMetrics.dropped
                    let shown = max(0, frames - lastMetrics.frames - drops)
                    flow.displayFPS = Int((Double(shown) * 1e9 / Double(now - lastMetrics.at)).rounded())
                    flow.rendererDrops = drops
                }
                lastMetrics = (now, frames, dropped)
            }
            reportFlow?(flow)
        }
    }
    var qualityMeter = VideoQualityMeter()
    var videoRendererBusy: Bool { canvas.videoRendererBusy }
    var videoQueueUs: UInt32?
    var stageLatency: StageLatency? { canvas.stageLatency }
    func updateLatency(_ latency: StageLatency?) {
        guard !isFloatingChild else { return }
        canvas.stageLatency = canvas.reconnecting ? nil : latency
    }
    func setLatencyOverlayVisible(_ visible: Bool) {
        canvas.showLatencyOverlay = isFloatingChild ? false : visible
    }

    var isWaitingForFrame: Bool { canvas.isWaitingForFrame }
    var acceptsRemoteInteraction: Bool { canvas.acceptsRemoteInteraction }
    var allowsContextPoll: Bool { canvas.allowsContextPoll }

    func display(_ data: Data, width: Int, height: Int) {
        guard !isFloatingChild || !canvas.reconnecting else { return }
        guard width > 0, height > 0, width <= 4096, height <= 2160,
              data.count == width * height * 4,
              let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return }
        if isFloatingChild, canvas.isWaitingForFrame, Self.looksBlank(data, width: width, height: height) {
            // Chromium can publish an empty backing surface before painting.
            // Never restart the deadline: a genuinely white popup must still open.
            blankFrame = image
            if blankFrameTask == nil {
                blankFrameTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(66)) } catch { return }
                    guard let self, let image = self.blankFrame, self.canvas.isWaitingForFrame,
                          !self.canvas.reconnecting else { return }
                    self.display(image)
                }
            }
            return
        }
        display(image)
    }

    private static func looksBlank(_ data: Data, width: Int, height: Int) -> Bool {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for y in stride(from: 0, to: height, by: max(1, height / 48)) {
                for x in stride(from: 0, to: width, by: max(1, width / 64)) {
                    let i = (y * width + x) * 4
                    let alpha = Int(bytes[i + 3])
                    if alpha > 16, Int(min(bytes[i], bytes[i + 1], bytes[i + 2])) < alpha - 6 { return false }
                }
            }
            return true
        }
    }

    private func cancelBlankFrame() {
        blankFrameTask?.cancel()
        blankFrameTask = nil
        blankFrame = nil
    }

    private func finishFirstFrame() {
        cancelBlankFrame()
        finishEntry()
        firstFrameReady?()
        if isRemoteDesktop {
            requestTextContext?("desktop-first-frame")
            sendDesktopDynamicResizeNow()
        }
        if window?.isKeyWindow == true { canvas.refreshTextContext() }
    }

    private func display(_ image: CGImage) {
        let previous = canvas.imageRect
        if requestResize != nil && !isRemoteDesktop {
            let pixels = CGSize(width: image.width, height: image.height)
            if lastFrameSize != pixels {
                lastFrameSize = pixels
                checkFrameAspect()
            }
            guard correctedContentSize == correction(for: pixels) else {
                pendingImage = image
                return
            }
            canvas.layer?.contentsScale = CGFloat(image.width) / hostContentSize.width
        }
        pendingImage = nil
        cancelVideoRetry()
        canvas.clearVideo()
        let previousSize = (canvas.layer?.contents as AnyObject?).flatMap {
            CFGetTypeID($0 as CFTypeRef) == CGImage.typeID ? unsafeDowncast($0, to: CGImage.self) : nil
        }.map { ($0.width, $0.height) }
        canvas.layer?.contents = image
        if isFloatingChild, previousSize == nil || previousSize! != (image.width, image.height) {
            window?.invalidateShadow()
        }
        let wasWaiting = canvas.isWaitingForFrame
        canvas.recordDragFrame()
        canvas.setWaitingForFrame(false)
        if wasWaiting { finishFirstFrame() }
        if previous != canvas.imageRect { canvas.updateCaretAnchor() }
    }

    private struct PendingVideo {
        let packet: VideoToolboxCodec.DisplayPacket
        let width: Int
        let height: Int
        let codec: UInt8
        let keyframe: Bool
        let decodeOnly: Bool
        let deadline: UInt64
        let complete: (Bool) -> Void
    }

    private var pendingVideo: [PendingVideo] = []
    private var videoRetry: Task<Void, Never>?
    private var rendererRequest = 0

    private func stopRendererWait() {
        guard let timer = videoRetry else { return }
        rendererRequest &+= 1
        timer.cancel()
        videoRetry = nil
        canvas.renderer.stopRequestingMediaData()
    }

    private func cancelVideoRetry() {
        stopRendererWait()
        let cancelled = pendingVideo
        pendingVideo.removeAll()
        for frame in cancelled { frame.complete(false) }
    }

    private func retryVideoWhenReady() {
        guard videoRetry == nil else { return }
        let request = rendererRequest
        let renderer = canvas.renderer
        // Only subscribe under pressure. Keep an independent watchdog for a stalled decoder.
        videoRetry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            guard let self else { renderer.stopRequestingMediaData(); return }
            guard request == self.rendererRequest else { return }
            self.stopRendererWait()
            self.drainVideo()
            if !self.pendingVideo.isEmpty {
                self.cancelVideoRetry()
                self.canvas.resetVideoChain()
            }
        }
        renderer.requestMediaDataWhenReady(on: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, request == self.rendererRequest else { return }
                self.drainVideo()
                if self.pendingVideo.isEmpty { self.stopRendererWait() }
            }
        }
    }

    private func drainVideo() {
        while !pendingVideo.isEmpty && !canvas.videoRendererBusy {
            let frame = pendingVideo.removeFirst()
            let skip = frame.decodeOnly || (!pendingVideo.isEmpty && frame.deadline < DispatchTime.now().uptimeNanoseconds)
            let submitted = submitVideo(frame.packet, width: frame.width, height: frame.height, codec: frame.codec,
                                        keyframe: frame.keyframe, decodeOnly: skip, deadlineNs: frame.deadline)
            frame.complete(submitted)
        }
    }

    func displayVideo(_ packet: VideoToolboxCodec.DisplayPacket, width: Int, height: Int, codec: UInt8,
                      keyframe: Bool, decodeOnly: Bool, deadlineNs: UInt64, complete: @escaping (Bool) -> Void) {
        guard !isFloatingChild || !canvas.reconnecting,
              width > 0, height > 0, width <= 4096, height <= 2160 else { return complete(false) }
        if keyframe { cancelVideoRetry() }
        if pendingVideo.count >= 2 {
            drainVideo()
            guard pendingVideo.count < 2 else {
                cancelVideoRetry()
                canvas.resetVideoChain()
                return complete(false)
            }
        }
        pendingVideo.append(PendingVideo(packet: packet, width: width, height: height, codec: codec,
                                         keyframe: keyframe, decodeOnly: decodeOnly, deadline: deadlineNs, complete: complete))
        drainVideo()
        if pendingVideo.isEmpty { stopRendererWait() } else { retryVideoWhenReady() }
    }

    private func correction(for pixels: CGSize) -> CGSize? {
        let scale = min(hostContentSize.width / pixels.width, hostContentSize.height / pixels.height)
        let picture = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        // Account for backing scale and even dimensions required by the encoder.
        let tolerance = max(2, 2 * scale)
        if abs(picture.width - hostContentSize.width) <= tolerance &&
           abs(picture.height - hostContentSize.height) <= tolerance { return nil }
        return picture
    }

    // Geometry and frames travel on different streams. Give geometry a
    // chance to arrive before correcting a persistent mismatch locally.
    private func checkFrameAspect() {
        aspectCheck?.cancel()
        guard !isRemoteDesktop, requestResize != nil, let pixels = lastFrameSize,
              liveResizeStart == nil, pendingResize == nil else { return }
        let correction = correction(for: pixels)
        guard correctedContentSize != correction else { return }
        aspectCheck = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
            guard let self, self.lastFrameSize == pixels, self.liveResizeStart == nil,
                  self.pendingResize == nil, !self.canvas.reconnecting else { return }
            self.correctedContentSize = correction
            self.applyHostSize()
            if let image = self.pendingImage { self.display(image) }
        }
    }

    private func submitVideo(_ packet: VideoToolboxCodec.DisplayPacket, width: Int, height: Int, codec: UInt8, keyframe: Bool, decodeOnly: Bool, deadlineNs: UInt64) -> Bool {
        let previous = canvas.imageRect
        if requestResize != nil, hostContentSize.width > 0 {
            canvas.layer?.contentsScale = CGFloat(width) / hostContentSize.width
        }
        guard canvas.displayVideo(packet, width: width, height: height, codec: codec, keyframe: keyframe,
                                  decodeOnly: decodeOnly && !canvas.isWaitingForFrame, deadlineNs: deadlineNs) else { return false }
        pendingImage = nil
        let pixels = CGSize(width: width, height: height)
        if lastFrameSize != pixels {
            lastFrameSize = pixels
            checkFrameAspect()
        }
        let wasWaiting = canvas.isWaitingForFrame
        canvas.recordDragFrame()
        canvas.setWaitingForFrame(false)
        if wasWaiting { finishFirstFrame() }
        if previous != canvas.imageRect { canvas.updateCaretAnchor() }
        return true
    }
}

@MainActor
final class RemoteWindowControls: NSView {
    private static let capsuleRadius: CGFloat = 16
    private let capsule = NSVisualEffectView()
    private var hoverArea: NSTrackingArea?
    private(set) var isRevealed = false
    private let requestClose: () -> Void

    init(requestClose: @escaping () -> Void) {
        self.requestClose = requestClose
        super.init(frame: .zero)

        capsule.material = .popover
        capsule.blendingMode = .withinWindow
        capsule.state = .active
        capsule.wantsLayer = true
        capsule.layer?.cornerRadius = Self.capsuleRadius
        capsule.layer?.masksToBounds = true
        capsule.alphaValue = 0
        capsule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(capsule)

        let items = NSStackView(views: [
            button("line.3.horizontal", String(localized: "Move Window"), nil),
            button("minus", String(localized: "Minimize Window"), #selector(minimizeWindow)),
            button("arrow.up.left.and.arrow.down.right", String(localized: "Zoom Window"), #selector(zoomWindow)),
            button("xmark", String(localized: "Close Window"), #selector(closeWindow))
        ])
        items.spacing = 2
        items.translatesAutoresizingMaskIntoConstraints = false
        capsule.addSubview(items)
        NSLayoutConstraint.activate([
            capsule.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            capsule.centerXAnchor.constraint(equalTo: centerXAnchor),
            capsule.heightAnchor.constraint(equalToConstant: 32),
            items.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
            items.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 5),
            items.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -5)
        ])
    }

    required init?(coder: NSCoder) { nil }

    private func button(_ symbol: String, _ label: String, _ action: Selector?) -> NSView {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium)) ?? NSImage()
        let view: NSView
        if let action {
            let button = NSButton(image: image, target: self, action: action)
            button.isBordered = false
            button.setAccessibilityLabel(label)
            view = button
        } else {
            view = NSImageView(image: image)
        }
        view.toolTip = label
        view.widthAnchor.constraint(equalToConstant: 26).isActive = true
        view.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return view
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited, .mouseMoved],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { updateHover(with: event) }
    override func mouseMoved(with event: NSEvent) { updateHover(with: event) }
    override func mouseExited(with event: NSEvent) { reveal(false) }

    private func updateHover(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        reveal(bounds.contains(point) && (isRevealed || point.y >= bounds.maxY - 5))
    }

    private func reveal(_ revealed: Bool) {
        guard isRevealed != revealed else { return }
        isRevealed = revealed
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15
            capsule.animator().alphaValue = revealed ? 1 : 0
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isRevealed, let superview else { return nil }
        let location = convert(point, from: superview)
        guard capsule.frame.contains(location),
              NSBezierPath(roundedRect: capsule.frame, xRadius: Self.capsuleRadius, yRadius: Self.capsuleRadius)
                  .contains(location) else { return nil }
        return (super.hitTest(point) as? NSButton) ?? self
    }

    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }

    @objc private func minimizeWindow() { window?.miniaturize(nil) }
    @objc private func zoomWindow() { window?.zoom(nil) }
    @objc private func closeWindow() { requestClose() }
}

@MainActor
final class RemoteCanvas: NSView, @preconcurrency NSTextInputClient {
    let id: UInt64
    let deliver: (RemoteInput) -> Void
    var localIME: Bool
    private let composition = NSTextField(labelWithString: "")
    let indicator: WaitingFrameIndicator
    private let showsConnectionUI: Bool
    private var animateEntry: Bool
    private var latencyHUD: StageLatencyHUD?

    static func waitingForFrameText(bundle: Bundle = .main) -> String {
        String(localized: "Waiting for picture…", bundle: bundle)
    }

    private(set) var isWaitingForFrame: Bool
    var showsWaitingForFrame: Bool { indicator.showing }
    var acceptsRemoteInteraction: Bool { !isWaitingForFrame && !reconnecting }

    func setWaitingForFrame(_ waiting: Bool) {
        guard waiting != isWaitingForFrame else { return }
        isWaitingForFrame = waiting
        if showsConnectionUI, !reconnecting { indicator.show(waiting, revealFrame: !waiting && animateEntry) }
        if !waiting { animateEntry = false }
    }
    var stageLatency: StageLatency? {
        didSet {
            if stageLatency != oldValue { refreshLatencyHUD() }
        }
    }
    var showLatencyOverlay = false {
        didSet {
            if showLatencyOverlay != oldValue { refreshLatencyHUD() }
        }
    }

    private func refreshLatencyHUD() {
        guard showLatencyOverlay, let stageLatency else {
            latencyHUD?.isHidden = true
            return
        }
        let hud: StageLatencyHUD
        if let latencyHUD {
            hud = latencyHUD
        } else {
            hud = StageLatencyHUD()
            latencyHUD = hud
            hud.translatesAutoresizingMaskIntoConstraints = false
            addSubview(hud, positioned: .below, relativeTo: composition)
            NSLayoutConstraint.activate([
                hud.topAnchor.constraint(equalTo: topAnchor, constant: 8),
                hud.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                hud.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8)
            ])
        }
        hud.update(stageLatency)
        hud.isHidden = false
    }
    private var marked = NSAttributedString()
    private var selection = NSRange(location: 0, length: 0)
    private var interpretedEvent: NSEvent?
    private var discardingComposition = false
    private var forwardedKeys = Set<UInt16>()
    private enum KeyRoute { case down, up, equivalent }
    private var heldKeys: [(NSEvent, KeyRoute)] = []
    private var pendingTextContext: String?
    var requestTextContext: ((String) -> Void)?
    var reconnecting = false {
        didSet {
            if showsConnectionUI && reconnecting {
                indicator.showInterruption()
            } else if showsConnectionUI {
                indicator.show(isWaitingForFrame)
            }
            if reconnecting {
                setPointerLocked(false)
                flushDrag(discard: true)
                discardHeldKeys()
                cancelComposition()
                forwardedKeys.removeAll()
                buttons = 0
                setDropHighlight(false)
            }
        }
    }
    var inputPaused = false {
        didSet {
            if inputPaused {
                flushDrag(discard: true)
                discardHeldKeys()
                cancelComposition()
            }
        }
    }
    var observeOnly = false {
        didSet {
            if observeOnly {
                setPointerLocked(false)
                flushDrag(discard: true)
                discardHeldKeys()
                cancelComposition()
                forwardedKeys.removeAll()
                buttons = 0
                setDropHighlight(false)
            }
        }
    }
    var capturesSystemShortcuts = false
    var displayVideoImmediately = false
    private(set) var pointerLocked = false
    var onPointerLockChanged: ((Bool) -> Void)?
    private var remoteCursorKind = "arrow"

    func setPointerLocked(_ locked: Bool) {
        let next = locked && acceptsRemoteInteraction && !observeOnly && !reconnecting
        guard pointerLocked != next else { return }
        pointerLocked = next
        if next {
            CGAssociateMouseAndMouseCursorPosition(0)
            NSCursor.hide()
        } else {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
            applyRemoteCursor(remoteCursorKind)
        }
        onPointerLockChanged?(next)
    }

    func applyRemoteCursor(_ kind: String) {
        remoteCursorKind = kind
        guard !pointerLocked, !observeOnly, window?.isKeyWindow == true else { return }
        let cursor: NSCursor
        switch kind {
        case "iBeam": cursor = .iBeam
        case "pointingHand": cursor = .pointingHand
        case "openHand": cursor = .openHand
        case "closedHand": cursor = .closedHand
        case "crosshair": cursor = .crosshair
        case "resizeLeftRight": cursor = .resizeLeftRight
        case "resizeUpDown": cursor = .resizeUpDown
        default: cursor = .arrow
        }
        cursor.set()
    }
    var editableText = false {
        didSet { if !editableText { cancelComposition() } }
    }
    var caret: RemoteWindowContext.Caret? {
        didSet { if oldValue != caret { updateCaretAnchor() } }
    }
    let onDropFiles: ((RemoteFileDrop) -> Void)?
    var requestResync: (() -> Void)?
    var onBeforePaste: (() -> Void)?
    var acceptsFileDrops: Bool { acceptsRemoteInteraction && !observeOnly && onDropFiles != nil }
    var compositionView: NSView { composition }

    private let videoLayer = AVSampleBufferDisplayLayer()
    var renderer: AVSampleBufferVideoRenderer { videoLayer.sampleBufferRenderer }
    var videoRendererBusy: Bool {
        let renderer = videoLayer.sampleBufferRenderer
        return renderer.status != .failed && !renderer.isReadyForMoreMediaData
    }
    private var waitingForVideoKeyframe = false
    private var videoFormat: CMVideoFormatDescription?
    private var videoCodecTag: UInt8 = 0
    private var videoPixelSize: CGSize = .zero
    private var hasVideoFrame = false
    private var lastVideoResyncAt: CFAbsoluteTime = 0
    var allowsContextPoll: Bool { acceptsRemoteInteraction && buttons == 0 && !inputPaused }
    private var buttons: UInt32 = 0
    private var lastClick: TimeInterval = 0
    var imageRect: CGRect {
        let pixelSize: CGSize
        if hasVideoFrame && videoPixelSize.width > 0 && videoPixelSize.height > 0 {
            pixelSize = videoPixelSize
        } else if let image = layer?.contents, CFGetTypeID(image as CFTypeRef) == CGImage.typeID {
            let cgImage = unsafeDowncast(image as AnyObject, to: CGImage.self)
            pixelSize = CGSize(width: cgImage.width, height: cgImage.height)
        } else {
            return bounds
        }
        // The video renderer fits pixels to its layer independently of
        // AppKit's backing scale, including when crossing Retina displays.
        if !hasVideoFrame, let layer, layer.contentsGravity == .topLeft {
            let scale = layer.contentsScale > 0 ? layer.contentsScale : 1
            let width = pixelSize.width / scale
            let height = pixelSize.height / scale
            return CGRect(x: bounds.minX, y: bounds.maxY - height, width: width, height: height)
        }
        let scale = min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
        // Rounding the fitted dimension up by an ulp can put pointer coordinates outside the canvas.
        let width = min(bounds.width, pixelSize.width * scale)
        let height = min(bounds.height, pixelSize.height * scale)
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    init(id: UInt64, localIME: Bool = false, waitingForFrame: Bool = false, showsConnectionUI: Bool = true, wallpaper: Data? = nil,
         hostName: String = "", hostModel: String? = nil, appName: String = "", animateEntry: Bool = false,
         onDropFiles: ((RemoteFileDrop) -> Void)? = nil,
         deliver: @escaping (RemoteInput) -> Void) {
        self.id = id
        self.showsConnectionUI = showsConnectionUI
        indicator = WaitingFrameIndicator(preview: wallpaper, name: hostName, model: hostModel, appName: appName)
        self.animateEntry = animateEntry
        self.isWaitingForFrame = waitingForFrame
        self.deliver = deliver
        self.localIME = localIME
        self.onDropFiles = onDropFiles
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        videoLayer.videoGravity = .resizeAspect
        videoLayer.zPosition = -1
        videoLayer.isHidden = true
        layer?.insertSublayer(videoLayer, at: 0)
        composition.wantsLayer = true
        composition.layer?.zPosition = 100
        composition.drawsBackground = true
        composition.backgroundColor = .textBackgroundColor
        composition.isHidden = true
        addSubview(composition)
        if showsConnectionUI {
            indicator.translatesAutoresizingMaskIntoConstraints = false
            indicator.show(waitingForFrame)
            addSubview(indicator, positioned: .below, relativeTo: composition)
            NSLayoutConstraint.activate([
                indicator.leadingAnchor.constraint(equalTo: leadingAnchor),
                indicator.trailingAnchor.constraint(equalTo: trailingAnchor),
                indicator.topAnchor.constraint(equalTo: topAnchor),
                indicator.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        updateVideoLayerFrame()
    }

    func updateVideoLayerFrame() {
        guard hasVideoFrame else { return }
        let target = imageRect
        guard videoLayer.frame != target else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = target
        CATransaction.commit()
    }

    func clearVideo() {
        guard hasVideoFrame || videoFormat != nil else { return }
        hasVideoFrame = false
        videoPixelSize = .zero
        videoFormat = nil
        videoCodecTag = 0
        videoLayer.isHidden = true
        videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func resetVideoChain() {
        videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
        videoFormat = nil
        waitingForVideoKeyframe = true
        triggerVideoResync()
    }

    private func triggerVideoResync() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastVideoResyncAt >= 0.25 else { return }
        lastVideoResyncAt = now
        requestResync?()
    }

    func displayVideo(_ packet: VideoToolboxCodec.DisplayPacket, width: Int, height: Int, codec: UInt8, keyframe: Bool, decodeOnly: Bool, deadlineNs: UInt64) -> Bool {
        if videoLayer.sampleBufferRenderer.status == .failed {
            resetVideoChain()
            return false
        }
        if waitingForVideoKeyframe && !keyframe {
            triggerVideoResync()
            return false
        }
        let dimensionsChanged = Int(videoPixelSize.width) != width || Int(videoPixelSize.height) != height
        let codecChanged = videoCodecTag != codec
        if keyframe || videoFormat == nil || dimensionsChanged || codecChanged {
            if let format = VideoToolboxCodec.makeFormatDescription(codec: codec, parameterSets: packet.parameters) {
                if videoFormat != nil && (dimensionsChanged || codecChanged) {
                    videoLayer.sampleBufferRenderer.flush()
                }
                videoFormat = format
                videoCodecTag = codec
            } else if keyframe || videoFormat == nil || dimensionsChanged || codecChanged {
                resetVideoChain()
                return false
            }
        }
        let skip = decodeOnly && hasVideoFrame && !dimensionsChanged && !codecChanged && !keyframe
        guard let activeFormat = videoFormat,
              let sampleBuffer = VideoToolboxCodec.makeDisplaySampleBuffer(
                  from: packet, format: activeFormat, decodeOnly: skip,
                  deadlineNs: deadlineNs, displayImmediately: displayVideoImmediately),
              videoLayer.sampleBufferRenderer.isReadyForMoreMediaData else {
            resetVideoChain()
            return false
        }
        waitingForVideoKeyframe = false
        videoLayer.sampleBufferRenderer.enqueue(sampleBuffer)
        if skip { return false }
        videoPixelSize = CGSize(width: width, height: height)
        hasVideoFrame = true
        layer?.contents = nil
        if videoLayer.isHidden { videoLayer.isHidden = false }
        updateVideoLayerFrame()
        return true
    }

    // Keep only the latest position between samples. Button/key transitions
    // flush it first so the final drag still arrives before mouse-up.
    private var bufferedDrag: RemoteInput?
    private var dragDeadline: DispatchTime = .now()
    private var dragTimer: DispatchWorkItem?
    var reportFlow: ((FrameFlow) -> Void)?
    private var dragStart: UInt64 = 0
    private var dragEvents = 0, dragSent = 0, dragFrames = 0
    private var lastFrameNs: UInt64 = 0, maxGapNs: UInt64 = 0
    private static let dragLog = Logger(subsystem: "io.github.nako-arkrin.sra", category: "drag")

    func recordDragFrame() {
        guard dragStart != 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        maxGapNs = max(maxGapNs, now - lastFrameNs)
        lastFrameNs = now
        dragFrames += 1
    }

    private func flushDrag(discard: Bool = false) {
        dragTimer?.cancel()
        dragTimer = nil
        let input = bufferedDrag
        bufferedDrag = nil
        if discard { dragStart = 0; return }
        guard let input, acceptsRemoteInteraction else { return }
        dragDeadline = .now() + .milliseconds(8)
        dragSent += 1
        deliver(input)
    }

    private func finishDrag() {
        guard dragStart != 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = (now - dragStart) / 1_000_000
        dragStart = 0
        guard elapsed >= 250 else { return }
        let gap = max(maxGapNs, now - lastFrameNs) / 1_000_000
        let latency = stageLatency
        let report = "duration_ms=\(elapsed) events=\(dragEvents) sent=\(dragSent) frames=\(dragFrames) max_gap_ms=\(gap)"
            + " rtt_us=\(latency.map { Int($0.rttUs) } ?? -1) capture_us=\(latency?.captureUs.map(Int.init) ?? -1)"
            + " encode_us=\(latency?.encodeUs.map(Int.init) ?? -1) send_queue_us=\(latency?.sendQueueUs.map(Int.init) ?? -1)"
            + " client_queue_us=\(latency?.clientQueueUs.map(Int.init) ?? -1)"
        var flow = FrameFlow(durationMs: elapsed, submitted: dragFrames, maxGapMs: gap, dragSent: dragSent)
        if let latency { flow.peak = latency }
        reportFlow?(flow)
        Self.dragLog.notice("\(report, privacy: .public)")
    }

    private func send(_ event: RemoteInput.Event, source: NSEvent) {
        guard acceptsRemoteInteraction, !observeOnly else { return }
        let input = RemoteInput(window: WireID(value: id), modifiers: RemoteInput.modifiers(source.modifierFlags), event: event)
        if let point = event.pointer, point.buttons != 0, point.clickCount == nil {
            if dragStart == 0 {
                dragStart = DispatchTime.now().uptimeNanoseconds
                lastFrameNs = dragStart
                maxGapNs = 0
                dragFrames = 0
                dragEvents = 0
                dragSent = 0
                dragDeadline = .now()
            }
            dragEvents += 1
            if let pending = bufferedDrag, pending.modifiers != input.modifiers { flushDrag() }
            bufferedDrag = input
            if DispatchTime.now() >= dragDeadline {
                flushDrag()
            } else if dragTimer == nil {
                let work = DispatchWorkItem { [weak self] in self?.flushDrag() }
                dragTimer = work
                DispatchQueue.main.asyncAfter(deadline: dragDeadline, execute: work)
            }
            return
        }
        flushDrag()
        deliver(input)
        if event.pointer?.buttons == 0 { finishDrag() }
    }

    private func key(_ event: NSEvent, pressed: Bool) {
        guard let usage = RemoteInput.usage(for: event.keyCode) else { return }
        send(.init(key: .init(usage: usage, pressed: pressed)), source: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !observeOnly, event.modifierFlags.contains(.command),
              let usage = RemoteInput.usage(for: event.keyCode) else { return false }
        if capturesSystemShortcuts {
            // Keep Cmd+Q and Ctrl+Cmd+F local so the user can always exit fullscreen or quit the viewer.
            if usage == 0x14 || (usage == 0x09 && event.modifierFlags.contains(.control)) {
                return false
            }
        } else if [UInt32(0x2b), 0x14, 0x0b].contains(usage) {
            return false
        }
        if usage == 0x19 { onBeforePaste?() }
        route(event, as: .equivalent)
        return true
    }

    override func keyDown(with event: NSEvent) {
        // Ctrl+Option+Esc unlocks relative pointer mode immediately.
        if pointerLocked && event.keyCode == 53 &&
           event.modifierFlags.contains(.control) && event.modifierFlags.contains(.option) {
            setPointerLocked(false)
            return
        }
        route(event, as: .down)
    }
    override func keyUp(with event: NSEvent) { route(event, as: .up) }

    private func route(_ event: NSEvent, as route: KeyRoute) {
        guard acceptsRemoteInteraction, !observeOnly else { return }
        if let request = pendingTextContext {
            // Do not let shortcuts or navigation wait for a caret query.
            // Once a text key is held, preserve the entire sequence.
            if heldKeys.isEmpty && (event.modifierFlags.contains(.command)
                || event.modifierFlags.contains(.control) || forwardedKeys.contains(event.keyCode)
                || (!hasMarkedText() && Self.nonTextKeys.contains(event.keyCode))) {
                dispatchKey(event, as: route)
                return
            }
            if heldKeys.count < 64 {
                heldKeys.append((event, route))
                return
            }
            finishTextContext(request)
        }
        dispatchKey(event, as: route)
    }

    private func dispatchKey(_ event: NSEvent, as route: KeyRoute) {
        switch route {
        case .equivalent:
            key(event, pressed: true)
            key(event, pressed: false)
        case .up:
            if forwardedKeys.remove(event.keyCode) != nil { key(event, pressed: false) }
        case .down:
            routeKeyDown(event)
        }
    }

    func refreshTextContext() {
        guard localIME, !inputPaused, acceptsRemoteInteraction else { return }
        if displayVideoImmediately {
            // Desktop sessions always advertise an editable context.
            editableText = true
            return
        }
        guard let requestTextContext else { return }
        let request = UUID().uuidString
        pendingTextContext = request
        requestTextContext(request)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(65)) { [weak self] in
            self?.finishTextContext(request)
        }
    }

    func applyTextContext(editable: Bool, requestID: String?) {
        guard requestID == pendingTextContext else { return }
        editableText = editable
        if let requestID { finishTextContext(requestID) }
    }

    func discardHeldKeys() {
        pendingTextContext = nil
        heldKeys.removeAll()
    }

    func finishTextContext(_ request: String) {
        guard pendingTextContext == request else { return }
        let events = heldKeys
        discardHeldKeys()
        for (event, route) in events { dispatchKey(event, as: route) }
    }

    private static let nonTextKeys = [UInt16(36), 48, 51, 53, 76, 115, 116, 117, 119, 121, 123, 124, 125, 126]

    private func routeKeyDown(_ event: NSEvent) {
        let flags = event.modifierFlags
        if !localIME || !editableText || inputPaused || flags.contains(.command) || flags.contains(.control)
            || forwardedKeys.contains(event.keyCode) || (!hasMarkedText() && Self.nonTextKeys.contains(event.keyCode)) {
            forwardKeyDown(event)
        } else {
            interpretedEvent = event
            defer { interpretedEvent = nil }
            interpretKeyEvents([event])
        }
    }

    private func forwardKeyDown(_ event: NSEvent) {
        forwardedKeys.insert(event.keyCode)
        key(event, pressed: true)
    }

    override func doCommand(by selector: Selector) {
        if let event = interpretedEvent { forwardKeyDown(event) }
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        unmarkText()
        guard localIME, editableText, !inputPaused, !observeOnly, acceptsRemoteInteraction, !discardingComposition, !text.isEmpty,
              text.utf8.count <= 4096 else { return }
        let code = (interpretedEvent?.keyCode).flatMap { $0 <= 0x7f ? $0 : nil }
        deliver(RemoteInput(window: WireID(value: id), modifiers: 0, event: .init(textInsert: .init(text: text, macKeyCode: code))))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard localIME, editableText, !inputPaused, !observeOnly, acceptsRemoteInteraction else { return }
        marked = (string as? NSAttributedString) ?? NSAttributedString(string: string as? String ?? "")
        selection = selectedRange
        composition.attributedStringValue = marked
        composition.isHidden = !hasMarkedText()
        updateCaretAnchor()
    }

    func unmarkText() {
        marked = NSAttributedString()
        selection = NSRange(location: 0, length: 0)
        composition.isHidden = true
    }

    func cancelComposition() {
        guard hasMarkedText() else { return }
        discardingComposition = true
        inputContext?.discardMarkedText()
        unmarkText()
        discardingComposition = false
    }

    private func prepareMouseDown() {
        if let request = pendingTextContext { finishTextContext(request) }
        guard hasMarkedText() else { return }
        let text = marked.string
        cancelComposition()
        insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func hasMarkedText() -> Bool { marked.length != 0 }
    func markedRange() -> NSRange { NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: marked.length) }
    func selectedRange() -> NSRange { selection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle, .foregroundColor, .backgroundColor] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location < marked.length else { return nil }
        let available = NSRange(location: range.location, length: min(range.length, marked.length - range.location))
        actualRange?.pointee = available
        return marked.attributedSubstring(from: available)
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    private var caretAnchor: CGRect {
        let rect = imageRect
        return caret?.inImage(rect) ?? CGRect(x: rect.minX + 8, y: rect.minY + 8, width: 1, height: 16)
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = hasMarkedText() ? markedRange() : NSRange(location: 0, length: 0)
        return window?.convertToScreen(convert(caretAnchor, to: nil)) ?? .zero
    }

    func updateCaretAnchor() {
        if hasMarkedText() {
            composition.sizeToFit()
            let anchor = caretAnchor
            let size = composition.frame.size
            let maxX = max(4, bounds.maxX - size.width - 4)
            let maxY = max(4, bounds.maxY - size.height - 4)
            let clampedX = min(max(anchor.origin.x, 4), maxX)
            let clampedY = min(max(anchor.origin.y, 4), maxY)
            composition.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
            composition.layer?.zPosition = 100
            inputContext?.invalidateCharacterCoordinates()
        }
    }

    private func pointerIsInImage(_ event: NSEvent) -> Bool {
        imageRect.contains(convert(event.locationInWindow, from: nil))
    }

    private func move(_ event: NSEvent, clickCount: UInt32? = nil) {
        let point = convert(event.locationInWindow, from: nil)
        let rect = imageRect
        guard rect.width > 0, rect.height > 0 else { return }
        let x = max(0, min(1, (point.x - rect.minX) / rect.width))
        let y = max(0, min(1, (rect.maxY - point.y) / rect.height))
        send(.init(pointer: .init(x: Double(x), y: Double(y), buttons: buttons,
                                  clickCount: clickCount)), source: event)
    }

    private func press(_ event: NSEvent, button: UInt32) {
        guard acceptsRemoteInteraction, !observeOnly, pointerIsInImage(event) else { return }
        prepareMouseDown()
        buttons |= button
        move(event, clickCount: UInt32(clamping: event.clickCount))
    }

    private func release(_ event: NSEvent, button: UInt32) {
        guard buttons & button != 0 else { return }
        buttons &= ~button
        move(event, clickCount: UInt32(clamping: event.clickCount))
        refreshTextContext()
    }

    override func mouseDown(with event: NSEvent) { press(event, button: 1) }
    override func mouseUp(with event: NSEvent) { release(event, button: 1) }
    override func rightMouseDown(with event: NSEvent) { press(event, button: 2) }
    override func rightMouseUp(with event: NSEvent) { release(event, button: 2) }
    override func mouseDragged(with event: NSEvent) {
        if pointerLocked {
            sendRelativeDelta(event)
            return
        }
        if buttons & 1 != 0 { move(event) }
    }
    override func rightMouseDragged(with event: NSEvent) {
        if pointerLocked {
            sendRelativeDelta(event)
            return
        }
        if buttons & 2 != 0 { move(event) }
    }
    override func mouseMoved(with event: NSEvent) {
        if pointerLocked {
            sendRelativeDelta(event)
            return
        }
        if event.timestamp - lastClick > 0.008 { lastClick = event.timestamp; move(event) }
    }

    private func sendRelativeDelta(_ event: NSEvent) {
        guard acceptsRemoteInteraction, !observeOnly else { return }
        let dx = Int(event.deltaX.rounded())
        let dy = Int(event.deltaY.rounded())
        guard dx != 0 || dy != 0 else { return }
        deliver(RemoteInput(window: WireID(value: id), modifiers: RemoteInput.modifiers(event.modifierFlags),
                            event: .init(menuAction: "sra.desktop.rel:\(dx),\(dy)")))
    }
    override func scrollWheel(with event: NSEvent) {
        if observeOnly {
            super.scrollWheel(with: event)
            return
        }
        guard pointerIsInImage(event) else { return }
        move(event)
        // Standard external mouse wheels report line-based deltas (~1-3 per detent), while Host injects `.pixel`.
        let scale: Double = event.hasPreciseScrollingDeltas ? 1 : 28
        send(.init(scroll: .init(dx: event.scrollingDeltaX * scale, dy: event.scrollingDeltaY * scale)), source: event)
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
        guard acceptsFileDrops, !droppedFilePaths(from: sender).isEmpty else { return [] }
        setDropHighlight(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard acceptsFileDrops, !droppedFilePaths(from: sender).isEmpty else { return [] }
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
        guard acceptsFileDrops else { return false }
        let paths = droppedFilePaths(from: sender)
        guard !paths.isEmpty else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        let normalized = RemoteFileDrop.normalizedPoint(point, in: imageRect)
        onDropFiles?(RemoteFileDrop(window: WireID(value: id), paths: paths, x: normalized.x, y: normalized.y))
        return true
    }
}

final class StageLatencyHUD: NSVisualEffectView {
    private let labels = StageLatency.Stage.allCases.map { _ in NSTextField(labelWithString: "") }

    init() {
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        isHidden = true

        for label in labels {
            label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
        }
        let grid = NSGridView(views: [[labels[0], labels[1]], [labels[2], labels[3]],
                                      [labels[4], labels[5]]])
        grid.rowSpacing = 2
        grid.columnSpacing = 8
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            grid.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            grid.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ latency: StageLatency) {
        for (stage, label) in zip(StageLatency.Stage.allCases, labels) {
            label.stringValue = latency.label(stage)
        }
    }
}
