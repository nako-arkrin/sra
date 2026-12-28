import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import OSLog
import ScreenCaptureKit

enum HostLocalInput {
    static let syntheticTag: Int64 = 0x5352_4149 // "SRAI"
    private static let lock = NSLock()
    private static var lastSynthetic: [CGEventType: CFAbsoluteTime] = [:]
    private static var lastPhysicalAt: CFAbsoluteTime = 0
    private static var monitorTap: CFMachPort?
    private static var monitorSource: CFRunLoopSource?
    private static var monitorActive = false

    static let eventTypes: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
        .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
    ]

    static var isMonitoring: Bool { lock.withLock { monitorActive } }

    @MainActor
    static func startMonitoring() {
        guard !monitorActive, AXIsProcessTrusted() else { return }
        var mask: CGEventMask = 0
        for type in eventTypes { mask |= (1 << type.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let activeTap = HostLocalInput.lock.withLock({ HostLocalInput.monitorTap }) {
                        CGEvent.tapEnable(tap: activeTap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                if event.getIntegerValueField(.eventSourceUserData) != HostLocalInput.syntheticTag {
                    let now = CFAbsoluteTimeGetCurrent()
                    HostLocalInput.lock.withLock { HostLocalInput.lastPhysicalAt = now }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil
        ) else { return }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        lock.withLock {
            monitorTap = tap
            monitorSource = source
            monitorActive = true
        }
    }

    @MainActor
    static func stopMonitoring() {
        let (tap, source): (CFMachPort?, CFRunLoopSource?) = lock.withLock {
            defer {
                monitorTap = nil
                monitorSource = nil
                monitorActive = false
            }
            return (monitorTap, monitorSource)
        }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    static func recordSynthetic(_ type: CGEventType, at now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        lock.withLock { lastSynthetic[type] = now }
    }

    static func resetSynthetic() {
        lock.withLock {
            lastSynthetic.removeAll()
            lastPhysicalAt = 0
        }
    }

    static func isExplainedBySynthetic(type: CGEventType, age: TimeInterval,
                                       now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        let recorded: CFAbsoluteTime? = lock.withLock { lastSynthetic[type] }
        guard let recorded else { return false }
        let elapsed = now - recorded
        guard elapsed >= -0.05, elapsed < 3.5 else { return false }
        return abs(age - elapsed) < 0.25 || (elapsed < 0.15 && age < 0.25)
    }

    static func isActive(secondsSince: ((CGEventSourceStateID, CGEventType) -> TimeInterval)? = nil) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if secondsSince == nil {
            let (usingMonitor, lastPhysical): (Bool, CFAbsoluteTime) = lock.withLock {
                (monitorActive, lastPhysicalAt)
            }
            if usingMonitor {
                return lastPhysical > 0 && (now - lastPhysical) < 3
            }
        }
        let query = secondsSince ?? { CGEventSource.secondsSinceLastEventType($0, eventType: $1) }
        return eventTypes.contains { type in
            let age = query(.hidSystemState, type)
            guard age < 3 else { return false }
            return !isExplainedBySynthetic(type: type, age: age, now: now)
        }
    }

    static func makeRemoteSource() -> CGEventSource? { CGEventSource(stateID: .privateState) }
}

@MainActor
private final class HostDesktopBackdrop {
    private final class Window: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private var windows: [CGDirectDisplayID: Window] = [:]

    var windowIDs: Set<CGWindowID> {
        Set(windows.values.compactMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
    }

    func sync(displayIDs: Set<CGDirectDisplayID>) {
        for id in Array(windows.keys) where !displayIDs.contains(id) {
            windows.removeValue(forKey: id)?.orderOut(nil)
        }
        for id in displayIDs {
            ensure(displayID: id)
        }
    }

    func ensure(displayID: CGDirectDisplayID) {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }) else { return }
        if let existing = windows[displayID] {
            if existing.frame != screen.frame { existing.setFrame(screen.frame, display: true) }
            if !existing.isVisible { existing.orderFront(nil) }
            return
        }
        let window = Window(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.backgroundColor = .black
        window.isOpaque = true
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        window.orderFront(nil)
        windows[displayID] = window
    }

    func hideAll() {
        for window in windows.values { window.orderOut(nil) }
        windows.removeAll()
    }
}

@MainActor
final class MacHostBackend {
    typealias FileOpener = (URL, URL, Bool) async -> NSRunningApplication?

    private weak var model: AppModel?
    private var currentPolicy: HostPolicy { model?.policy ?? HostPolicy() }
    private let scan: () -> [InstalledApp]
    private let localTailscaleIPv4: () -> String?
    private let screenRecordingAllowed: () -> Bool
    private let peerIsTrusted: (String) -> Bool
    private let audioEnabled: () -> Bool
    private let virtualDisplay: HostVirtualDisplay
    private let desktopBackdrop = HostDesktopBackdrop()
    private let accessibilityAllowed: () -> Bool
    private var connectedPeers: Set<String> = []
    private var menuScan: Task<Void, Never>?
    private var menuSnapshot: (window: UInt64, pid: pid_t, launch: Date,
                               time: ContinuousClock.Instant, items: [RemoteWindowContext.Item])?

    private func clearMenuSnapshot() {
        menuScan?.cancel()
        menuScan = nil
        menuSnapshot = nil
    }
    private var audioDisplays: [SCDisplay] = []
    private struct DisplayFilter {
        let display: CGDirectDisplayID
        let target: CGWindowID
        let backdrops: Set<CGWindowID>
        let excluded: Set<CGWindowID>
        let filter: SCContentFilter
    }
    private var displayFilters: [UInt64: DisplayFilter] = [:]
    // The exclusion list and composited children come from the same scan.
    // Never reuse a filter across snapshots, even for an unchanged target.
    private var shareableWindows: [SCWindow] = [] {
        didSet { displayFilters.removeAll(keepingCapacity: true) }
    }
    private var shareableApplications: [SCRunningApplication] = []
    private var captureDisplayIDs: [UInt64: CGDirectDisplayID?] = [:]
    private var captureExcludedIDs: [UInt64: Set<CGWindowID>] = [:]
    private var compositedChildIDs: [UInt64: Set<CGWindowID>] = [:]
    private var audioStreams: [UInt64: AppAudioCapture] = [:]
    private var audioTargetPIDs: [UInt64: Set<pid_t>] = [:]
    private var lastClipboardChangeCount: Int?
    private var lastClipboardEncoded: Data = Data("null".utf8)
    private let fileOpener: FileOpener?
    private var stopped = false
    private var cachedIcons: [String: Data] = [:]
    private var catalogApps: [InstalledApp]?
    private var nextID: UInt64 = 0
    private var processes: [pid_t: (id: UInt64, launchDate: Date)] = [:]
    private var ownedLaunches: [UInt64: OwnedLaunch] = [:]
    // Placement authority for one new window, never its whole browser process.
    private var launchedWindows: [UInt64: OwnedLaunch] = [:]
    private var launchingApps: Set<String> = []
    private var launchDiagnostics: [pid_t: (until: ContinuousClock.Instant, next: ContinuousClock.Instant)] = [:]
    private var screenshotFailureAt: [UInt64: ContinuousClock.Instant] = [:]
    private var sessionPolicyLogged: Set<UInt64> = []
    // Retain only the catalog entry during a short enumeration gap. Capture and
    // input continue to require a surface in the current snapshot.
    struct WindowGrace<Value> {
        private var pending: [UInt64: (Value, ContinuousClock.Instant)] = [:]

        mutating func reconcile(previous: [UInt64: Value], current: Set<UInt64>,
                                now: ContinuousClock.Instant, eligible: (Value) -> Bool) -> [Value] {
            for (id, value) in previous where !current.contains(id) && pending[id] == nil {
                pending[id] = (value, now.advanced(by: .milliseconds(300)))
            }
            pending = pending.filter { id, entry in
                !current.contains(id) && now < entry.1 && eligible(entry.0)
            }
            return pending.values.map { $0.0 }
        }
    }
    private var wallpaperTask: Task<Void, Never>?
    private var wallpaperDesktop: WallpaperPreview.Desktop?
    private var wallpaperBytes: Data?

    private func clearWallpaper() {
        wallpaperTask?.cancel()
        wallpaperTask = nil
        wallpaperDesktop = nil
        wallpaperBytes = nil
    }

    private func prepareWallpaper() {
        guard !stopped, !connectedPeers.isEmpty, screenRecordingAllowed(),
              let desktop = WallpaperPreview.desktop(excluding: virtualDisplay.bounds) else {
            clearWallpaper()
            return
        }
        if wallpaperDesktop != desktop { clearWallpaper() }
        guard wallpaperTask == nil, wallpaperBytes == nil else { return }
        wallpaperDesktop = desktop
        wallpaperTask = Task(priority: .utility) { [weak self] in
            let bytes = await WallpaperPreview.current(desktop)
            guard !Task.isCancelled, let self, self.wallpaperDesktop == desktop else { return }
            self.wallpaperTask = nil
            guard !self.stopped, !self.connectedPeers.isEmpty, self.screenRecordingAllowed() else { return }
            self.wallpaperBytes = bytes
            StageDiagnostics.record(.host, .wallpaperPreview, bytes == nil ? .unavailable : .ok)
        }
    }

    private var windowGrace = WindowGrace<Surface>()
    private var windows: [UInt64: Surface] = [:]
    private var preexistingWindowIDs: Set<CGWindowID> = []
    private var placements: [UInt64: HostVirtualDisplay.Placement] = [:]
    private var nextDisplayRecovery: ContinuousClock.Instant?
    private var adoptedWindows: [CGWindowID: (app: InstalledApp, instance: UInt64)] = [:]
    private let windowCaptures = WindowCapturePool()
    private let videoCodec = VideoToolboxCodec()
    var audioReady: @Sendable () -> Void = {}
    var frameReady: @Sendable () -> Void = {}
    private var inputTarget: (pid: pid_t, windowID: CGWindowID, launchDate: Date, bounds: CGRect)?
    private var inputWindow: AXUIElement?
    private var inputFocusConfirmedAt: CFAbsoluteTime = 0
    private var inputBoundsCachedAt: CFAbsoluteTime = 0
    private var lastScrollWarp: CGPoint?
    private var buttons: UInt32 = 0
    private var keys: Set<CGKeyCode> = []
    private var savedHostCursor: CGPoint?
    private var cursorRestoreTask: Task<Void, Never>?
    private var pointer = CGPoint.zero
    private let remoteEventSource = HostLocalInput.makeRemoteSource()

    private struct Surface {
        let id: UInt64
        let instance: UInt64
        let app: InstalledApp
        let pid: pid_t
        let window: SCWindow
        var parentID: UInt64? = nil
    }

    private struct WindowStage: Decodable {
        let name: String
        let window: UInt64

        init(from decoder: Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            name = try fields.decode(String.self)
            window = try fields.decode(UInt64.self)
        }
    }

    struct LaunchIdentity: Equatable {
        let pid: pid_t
        let bundle: String
        let path: URL
        let launchedAt: Date

        init(pid: pid_t, bundle: String, path: URL, launchedAt: Date) {
            self.pid = pid
            self.bundle = bundle
            self.path = path
            self.launchedAt = launchedAt
        }

        init?(_ process: NSRunningApplication) {
            guard !process.isTerminated, let bundle = process.bundleIdentifier,
                  let path = process.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
                  let launchedAt = process.launchDate else { return nil }
            self.init(pid: process.processIdentifier, bundle: bundle, path: path, launchedAt: launchedAt)
        }
    }

    private struct OwnedLaunch {
        let app: String
        let peer: String
        let identity: LaunchIdentity
        let canQuit: Bool
        let placementEpoch: UUID?
    }

    enum DesktopDisplayTarget: Equatable {
        case virtual
        case physical(CGDirectDisplayID)
    }

    private struct DesktopSession {
        static let syntheticNativeWindowID: CGWindowID = 0x7FFF_FFFE
        let instance: UInt64
        let windowID: UInt64
        let peer: String
        var target: DesktopDisplayTarget
        var dynamicResolution: Bool = true
    }

    private struct MigratedDesktopWindow {
        let pid: pid_t
        let element: AXUIElement
        let originalOrigin: CGPoint
        let originalSize: CGSize
    }

    private struct DesktopFilterCache {
        let displayID: CGDirectDisplayID
        let excluded: Set<CGWindowID>
        let filter: SCContentFilter
    }

    private let desktopVirtualDisplay: HostVirtualDisplay
    private var desktopSession: DesktopSession?
    private var desktopDisplayFilter: DesktopFilterCache?
    private var lastDesktopDisplayScan: ContinuousClock.Instant?
    private var migratedDesktopWindows: [MigratedDesktopWindow] = []
    private var clientDisplayMetrics: (width: UInt32, height: UInt32, scale: UInt32)?
    private var desktopInputActive = false
    private var lastDesktopPointer: CGPoint?

    init(model: AppModel, scan: @escaping () -> [InstalledApp] = { InstalledApp.scan() },
         screenRecordingAllowed: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
         localTailscaleIPv4: @escaping () -> String? = Tailscale.localIPv4,
         audioEnabled: @escaping () -> Bool = { false },
         virtualDisplayEnabled: Bool = false,
         peerIsTrusted: @escaping (String) -> Bool = { _ in false },
         accessibilityAllowed: @escaping () -> Bool = AXIsProcessTrusted,
         makeVirtualScreen: (() -> HostVirtualDisplay.Screen?)? = nil,
         fileOpener: FileOpener? = nil) {
        self.model = model
        self.scan = scan
        self.localTailscaleIPv4 = localTailscaleIPv4
        self.screenRecordingAllowed = screenRecordingAllowed
        self.peerIsTrusted = peerIsTrusted
        self.audioEnabled = audioEnabled
        self.virtualDisplay = HostVirtualDisplay(enabled: virtualDisplayEnabled, makeScreen: makeVirtualScreen)
        self.desktopVirtualDisplay = HostVirtualDisplay(enabled: false, makeScreen: makeVirtualScreen)
        self.accessibilityAllowed = accessibilityAllowed
        self.fileOpener = fileOpener
    }

    func request(_ operation: String, body: Data) async -> Data? {
        if operation == "tailscale_ipv4" {
            return try? JSONEncoder().encode(localTailscaleIPv4() ?? "")
        }
        if !CoreSession.experimentalRemoteWindows {
            switch operation {
            case "capabilities", "windows": return Data("[]".utf8)
            case "remote_input_allowed": return Data("false".utf8)
            case "reset_input": return Data()
            case "apps": break
            default: return nil
            }
        }
        switch operation {
        case "capabilities":
            var capabilities = ["Qoi", "Lz4", "Input", "Clipboard", "WindowContext", "WindowResizeSync", "Files", "SharedDrive"]
            if screenRecordingAllowed() { capabilities.append("Audio") }
            if VideoToolboxCodec.isAvailable { capabilities.append(contentsOf: ["HardwareVideo", "VideoDatagram"]) }
            return (try? JSONEncoder().encode(capabilities)) ?? Data()
        case "host_model":
            return try? JSONEncoder().encode(MacDeviceModel.local)
        case "wallpaper_preview":
            prepareWallpaper()
            // A slow wallpaper provider must not block the session control loop.
            return wallpaperBytes ?? Data()
        case "read_clipboard": return readClipboard()
        case "write_clipboard":
            writeClipboard(body)
            return Data()
        case "audio": return audioBlocks(body)
        case "remote_input_allowed":
            return Data((remoteEventSource != nil && AXIsProcessTrusted() && screenRecordingAllowed() ? "true" : "false").utf8)
        case "local_input_active":
            HostLocalInput.startMonitoring()
            return Data((HostLocalInput.isActive() ? "true" : "false").utf8)
        case "windows": return await listWindows()
        case "window_stage":
            if let stage = try? JSONDecoder().decode(WindowStage.self, from: body),
               let event = StageDiagnostics.Event(rawValue: stage.name) {
                if event == .windowPolicyRejected {
                    guard let surface = windows[stage.window], launchDiagnostics[surface.pid] != nil,
                          sessionPolicyLogged.insert(stage.window).inserted else { return Data() }
                }
                switch event {
                case .windowCreateSent, .windowPolicyRejected, .firstFrameSent, .streamResyncRequested:
                    StageDiagnostics.record(.host, event, window: stage.window)
                case .quitRequested, .quitRejected:
                    StageDiagnostics.record(.host, event)
                default: break
                }
            }
            return Data()
        case "launch": return await launch(body)
        case "quit_owned": return Data((quitOwned(body) ? "true" : "false").utf8)
        case "open_file": return await openFile(body)
        case "capture": return await capture(body)
        case "stop_capture":
            if let id = try? JSONDecoder().decode(UInt64.self, from: body) { windowCaptures.stop(window: id) }
            return Data()
        case "input": return await inject(body)
        case "resize_window": return resizeWindow(body)
        case "window_context": return windowContext(body)
        case "window_context_input":
            struct Request: Decodable { let input: RemoteInput; let peer: String }
            guard let request = try? JSONDecoder().decode(Request.self, from: body) else { return nil }
            return await inject(request.input, peer: request.peer)
        case "reset_input":
            releaseInput()
            return Data()
        case "focus": return focusWindow(body)
        case "client_display":
            struct Metrics: Decodable { let width: UInt32; let height: UInt32; let scale: UInt32 }
            if let metrics = try? JSONDecoder().decode(Metrics.self, from: body) {
                clientDisplayMetrics = (metrics.width, metrics.height, metrics.scale)
                virtualDisplay.setPreferredMode(width: metrics.width, height: metrics.height, scale: metrics.scale)
                desktopVirtualDisplay.setPreferredMode(width: metrics.width, height: metrics.height, scale: metrics.scale)
            }
            return Data()
        case "is_running":
            guard let id = try? JSONDecoder().decode(UInt64.self, from: body) else { return nil }
            return Data((isInstanceRunning(id) ? "true" : "false").utf8)
        case "activate": return activateInstance(body)
        case "terminate": return nil
        case "apps":
            guard !stopped, let currentModel = model else { return nil }
            let scan = self.scan
            let existingIcons = cachedIcons
            let includeDesktop = !currentModel.remoteDesktopPeers.isEmpty
            let (snapshot, catalog, icons) = await Task.detached {
                let snapshot = scan()
                let (catalog, icons) = Self.catalog(from: snapshot, existingIcons: existingIcons,
                                                    includeRemoteDesktop: includeDesktop)
                return (snapshot, catalog, icons)
            }.value
            guard !stopped else { return catalog }
            catalogApps = snapshot
            cachedIcons = icons
            if !includeDesktop {
                // Only sync when remoteDesktopPeers is active so unnecessary policy updates aren't triggered during teardown
            } else {
                self.model?.syncInstalledFromCatalogIfNeeded(snapshot)
            }
            return catalog
        default: return nil
        }
    }

    func stop() {
        stopped = true
        displayFilters.removeAll()
        clearMenuSnapshot()
        HostLocalInput.stopMonitoring()
        stopAudio()
        windowCaptures.retain(windows: [])
        videoCodec.resetAll()
        releaseInput()
        restoreMigratedDesktopWindows()
        desktopSession = nil
        desktopDisplayFilter = nil
        lastDesktopDisplayScan = nil
        lastDesktopPointer = nil
        desktopVirtualDisplay.stop()
        desktopBackdrop.hideAll()
        virtualDisplay.stop()
        windows.removeAll()
        windowGrace = .init()
        clearWallpaper()
        preexistingWindowIDs.removeAll()
        placements.removeAll()
        launchedWindows.removeAll()
        adoptedWindows.removeAll()
    }

    func setVirtualDisplayEnabled(_ enabled: Bool) {
        if !enabled, virtualDisplay.bounds != nil { releaseInput() }
        if enabled != virtualDisplay.enabled {
            placements.removeAll()
            nextDisplayRecovery = nil
        }
        virtualDisplay.setEnabled(enabled)
        if !connectedPeers.isEmpty { startVirtualDisplayCreation() }
    }

    func setHostPeers(_ peers: Set<String>) {
        let wasEmpty = connectedPeers.isEmpty
        if connectedPeers != peers { placements.removeAll() }
        connectedPeers = peers
        if !peers.isEmpty { prepareWallpaper() }
        if peers.isEmpty {
            displayFilters.removeAll()
            clearMenuSnapshot()
            windowGrace = .init()
            clearWallpaper()
            releaseInput()
            stopAudio()
            windowCaptures.retain(windows: [])
            preexistingWindowIDs.removeAll()
            placements.removeAll()
            adoptedWindows.removeAll()
            restoreMigratedDesktopWindows()
            desktopSession = nil
            desktopDisplayFilter = nil
            lastDesktopDisplayScan = nil
            lastDesktopPointer = nil
            desktopVirtualDisplay.setEnabled(false)
            desktopBackdrop.hideAll()
            virtualDisplay.stop()
        } else {
            if wasEmpty {
                let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                preexistingWindowIDs = Set(list.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
            }
            startVirtualDisplayCreation()
            syncDesktopBackdrop()
        }
    }

    private func syncDesktopBackdrop() {
        guard !stopped, !connectedPeers.isEmpty else {
            desktopBackdrop.hideAll()
            return
        }
        var targetDisplays: Set<CGDirectDisplayID> = []
        if let vBounds = virtualDisplay.bounds,
           let vID = NSScreen.screens.compactMap({ $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID })
               .first(where: { CGDisplayBounds($0).equalTo(vBounds) }) {
            targetDisplays.insert(vID)
        }
        for surface in windows.values where surface.window.windowLayer == 0 {
            if let display = bestDisplay(for: surface.window.frame) {
                targetDisplays.insert(display.displayID)
            }
        }
        if targetDisplays.isEmpty && !virtualDisplay.enabled && desktopSession == nil {
            targetDisplays.insert(CGMainDisplayID())
        }
        // Never cover a physical display currently being viewed in full Screen Sharing mode.
        if let ds = desktopSession, case .physical(let viewedID) = ds.target {
            targetDisplays.remove(viewedID)
        }
        desktopBackdrop.sync(displayIDs: targetDisplays)
    }

    private var activeDesktopVirtualDisplay: HostVirtualDisplay {
        virtualDisplay.enabled ? virtualDisplay : desktopVirtualDisplay
    }

    private var activeDesktopVirtualBounds: CGRect? {
        virtualDisplay.bounds ?? desktopVirtualDisplay.bounds
    }

    private func canLaunchDesktop(for peer: String) -> Bool {
        !stopped && peerIsTrusted(peer) && currentPolicy.allowsRemoteDesktop(for: peer)
    }

    private func ensureDesktopVirtualDisplay() async -> CGRect? {
        if let metrics = clientDisplayMetrics {
            virtualDisplay.setPreferredMode(width: metrics.width, height: metrics.height, scale: metrics.scale)
            desktopVirtualDisplay.setPreferredMode(width: metrics.width, height: metrics.height, scale: metrics.scale)
        }
        if virtualDisplay.enabled {
            _ = await prepareVirtualDisplayScreen()
            return virtualDisplay.bounds
        }
        desktopVirtualDisplay.setEnabled(true)
        guard await desktopVirtualDisplay.prepareAsync(timeout: .seconds(2)) else {
            desktopVirtualDisplay.setEnabled(false)
            return nil
        }
        return desktopVirtualDisplay.bounds
    }

    private func stopDesktopSession() {
        restoreMigratedDesktopWindows()
        if let ds = desktopSession {
            windowCaptures.stop(window: ds.windowID)
            captureDisplayIDs.removeValue(forKey: ds.windowID)
            captureExcludedIDs.removeValue(forKey: ds.windowID)
            displayFilters.removeValue(forKey: ds.windowID)
            audioStreams.removeValue(forKey: ds.instance)?.stop()
            audioTargetPIDs.removeValue(forKey: ds.instance)
        }
        desktopSession = nil
        desktopDisplayFilter = nil
        lastDesktopDisplayScan = nil
        lastDesktopPointer = nil
        desktopVirtualDisplay.setEnabled(false)
        if desktopInputActive { releaseInput() }
        syncDesktopBackdrop()
    }

    /// Proportionally maps standard application windows currently on physical displays into the active
    /// Screen Sharing virtual display, recording original bounds so they can be restored cleanly on exit.
    @discardableResult
    func gatherPhysicalWindowsToVirtualDisplay(exitFullScreen: Bool = false) -> Int {
        guard !stopped, accessibilityAllowed(),
              let virtualBounds = activeDesktopVirtualBounds,
              virtualBounds.width >= 320, virtualBounds.height >= 240 else { return 0 }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let physicalBoundsList: [CGRect] = NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
                return nil
            }
            let bounds = CGDisplayBounds(id)
            return bounds.equalTo(virtualBounds) ? nil : bounds
        }
        guard !physicalBoundsList.isEmpty else { return 0 }

        var movedCount = 0
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  app.processIdentifier != ownPID,
                  !app.isTerminated, !app.isHidden else { continue }
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            guard let axWindows = axAttribute(axApp, kAXWindowsAttribute) as? [AXUIElement], !axWindows.isEmpty else {
                continue
            }
            for axWindow in axWindows {
                if (axAttribute(axWindow, kAXMinimizedAttribute) as? Bool) == true { continue }
                let subrole = axAttribute(axWindow, kAXSubroleAttribute) as? String ?? ""
                if !subrole.isEmpty && subrole != (kAXStandardWindowSubrole as String) && subrole != (kAXDialogSubrole as String) {
                    continue
                }
                if (axAttribute(axWindow, "AXFullScreen") as? Bool) == true {
                    if exitFullScreen {
                        AXUIElementSetAttributeValue(axWindow, "AXFullScreen" as CFString, kCFBooleanFalse)
                    }
                    continue
                }
                guard let currentBounds = accessibilityBounds(axWindow),
                      currentBounds.width >= 100, currentBounds.height >= 60 else { continue }
                let center = CGPoint(x: currentBounds.midX, y: currentBounds.midY)
                guard !virtualBounds.contains(center) else { continue }
                let sourceDisplay = physicalBoundsList.first(where: { $0.contains(center) })
                    ?? physicalBoundsList.first(where: { $0.intersects(currentBounds) })
                    ?? physicalBoundsList[0]

                let alreadySaved = migratedDesktopWindows.contains {
                    $0.pid == app.processIdentifier && CFEqual($0.element, axWindow)
                }
                if !alreadySaved {
                    migratedDesktopWindows.append(MigratedDesktopWindow(
                        pid: app.processIdentifier,
                        element: axWindow,
                        originalOrigin: currentBounds.origin,
                        originalSize: currentBounds.size
                    ))
                }

                let topInset: CGFloat = 38
                let usableW = max(320, virtualBounds.width - 16)
                let usableH = max(200, virtualBounds.height - topInset - 16)
                let newW = min(currentBounds.width, usableW)
                let newH = min(currentBounds.height, usableH)
                let relX = sourceDisplay.width > 0 ? (currentBounds.minX - sourceDisplay.minX) / sourceDisplay.width : 0.05
                let relY = sourceDisplay.height > 0 ? (currentBounds.minY - sourceDisplay.minY) / sourceDisplay.height : 0.08
                var targetX = virtualBounds.minX + max(8, min(virtualBounds.width - newW - 8, relX * virtualBounds.width))
                var targetY = virtualBounds.minY + max(topInset, min(virtualBounds.height - newH - 8, relY * virtualBounds.height))
                if targetX.isNaN || targetY.isNaN {
                    targetX = virtualBounds.minX + 24
                    targetY = virtualBounds.minY + topInset
                }

                if abs(newW - currentBounds.width) > 2 || abs(newH - currentBounds.height) > 2 {
                    var size = CGSize(width: newW, height: newH)
                    if let sizeVal = AXValueCreate(.cgSize, &size) {
                        _ = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal)
                    }
                }
                var origin = CGPoint(x: targetX, y: targetY)
                if let posVal = AXValueCreate(.cgPoint, &origin),
                   AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal) == .success {
                    movedCount += 1
                }
            }
        }
        return movedCount
    }

    func restoreMigratedDesktopWindows() {
        let saved = migratedDesktopWindows
        migratedDesktopWindows.removeAll()
        guard !saved.isEmpty, accessibilityAllowed() else { return }
        for entry in saved {
            guard let app = NSRunningApplication(processIdentifier: entry.pid), !app.isTerminated else { continue }
            var size = entry.originalSize
            if let sizeVal = AXValueCreate(.cgSize, &size) {
                _ = AXUIElementSetAttributeValue(entry.element, kAXSizeAttribute as CFString, sizeVal)
            }
            var origin = entry.originalOrigin
            if let posVal = AXValueCreate(.cgPoint, &origin) {
                _ = AXUIElementSetAttributeValue(entry.element, kAXPositionAttribute as CFString, posVal)
            }
        }
    }

    private func physicalDisplays(in displays: [SCDisplay]) -> [SCDisplay] {
        let vBounds = activeDesktopVirtualBounds
        let mainID = CGMainDisplayID()
        return displays
            .filter { d in vBounds.map { !d.frame.equalTo($0) } ?? true }
            .sorted { a, b in
                if (a.displayID == mainID) != (b.displayID == mainID) { return a.displayID == mainID }
                return a.frame.minX < b.frame.minX
            }
    }

    private func resolveDesktopDisplay(
        for session: DesktopSession,
        in displays: [SCDisplay]
    ) -> (display: SCDisplay, isVirtual: Bool, title: String)? {
        guard !displays.isEmpty else { return nil }
        let vBounds = activeDesktopVirtualBounds
        switch session.target {
        case .virtual:
            if let vBounds, let vDisplay = displays.first(where: { $0.frame.equalTo(vBounds) }) {
                return (vDisplay, true, String(localized: "Remote Desktop Virtual Display"))
            }
        case .physical(let targetID):
            let physical = physicalDisplays(in: displays)
            if let match = physical.first(where: { $0.displayID == targetID }),
               let index = physical.firstIndex(where: { $0.displayID == targetID }) {
                let label = Self.physicalDisplayTitle(index: index + 1, isMain: match.displayID == CGMainDisplayID(),
                                                      total: physical.count)
                return (match, false, label)
            }
        }
        let physical = physicalDisplays(in: displays)
        if let fallback = physical.first ?? displays.first {
            let isVirtual = vBounds.map { fallback.frame.equalTo($0) } ?? false
            let title = isVirtual
                ? String(localized: "Remote Desktop Virtual Display")
                : Self.physicalDisplayTitle(index: 1, isMain: fallback.displayID == CGMainDisplayID(),
                                            total: max(1, physical.count))
            return (fallback, isVirtual, title)
        }
        return nil
    }

    private static func physicalDisplayTitle(index: Int, isMain: Bool, total: Int) -> String {
        if total <= 1 || (index == 1 && isMain) {
            return String(localized: "Display 1 (Main)")
        }
        return String(localized: "Display \(index)")
    }

    private func bestDisplay(for frame: CGRect) -> SCDisplay? {
        audioDisplays.max { a, b in
            let ia = frame.intersection(a.frame)
            let ib = frame.intersection(b.frame)
            return (ia.isNull ? 0 : ia.width * ia.height) < (ib.isNull ? 0 : ib.width * ib.height)
        }.flatMap { display in
            let intersection = frame.intersection(display.frame)
            return (!intersection.isNull && intersection.width >= 1 && intersection.height >= 1) ? display : nil
        }
    }

    private func startVirtualDisplayCreation() {
        guard virtualDisplay.enabled else { return }
        nextDisplayRecovery = ContinuousClock.now.advanced(by: .seconds(4))
        guard virtualDisplay.startCreationIfNeeded() else {
            StageDiagnostics.record(.host, .virtualDisplayUnavailable, .display_creation)
            return
        }
        if virtualDisplay.bounds == nil {
            Task { @MainActor [weak self] in _ = await self?.prepareVirtualDisplayScreen() }
        }
    }

    private func prepareVirtualDisplayScreen() async -> Bool {
        guard await virtualDisplay.prepareAsync() else {
            StageDiagnostics.record(.host, .virtualDisplayUnavailable, .display_creation)
            return false
        }
        return true
    }

    private func virtualDisplayLaunchFailure() async -> Data? {
        guard virtualDisplay.enabled else { return nil }
        guard await prepareVirtualDisplayScreen() else { return Data(#""virtual_display_unavailable""#.utf8) }
        guard accessibilityAllowed() else {
            StageDiagnostics.record(.host, .virtualDisplayUnavailable, .accessibility)
            return Data(#""virtual_display_accessibility_denied""#.utf8)
        }
        return nil
    }

    func stopAudio() {
        for stream in audioStreams.values { stream.stop() }
        audioStreams.removeAll()
        audioTargetPIDs.removeAll()
    }

    struct ClipboardPayload: Codable, Equatable {
        let mime: String
        let data: [UInt8]
    }

    private func readClipboard() -> Data {
        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.changeCount
        if lastClipboardChangeCount == changeCount {
            return lastClipboardEncoded
        }
        lastClipboardChangeCount = changeCount
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            lastClipboardEncoded = Data("null".utf8)
            return lastClipboardEncoded
        }
        let utf8 = Array(text.utf8)
        guard utf8.count <= 1_048_576,
              let encoded = try? JSONEncoder().encode(ClipboardPayload(mime: "text/plain", data: utf8)) else {
            lastClipboardEncoded = Data("null".utf8)
            return lastClipboardEncoded
        }
        lastClipboardEncoded = encoded
        return encoded
    }

    private func writeClipboard(_ body: Data) {
        guard let payload = try? JSONDecoder().decode(ClipboardPayload.self, from: body),
              payload.mime == "text/plain", payload.data.count <= 1_048_576,
              let text = String(bytes: payload.data, encoding: .utf8) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastClipboardChangeCount = pasteboard.changeCount
        lastClipboardEncoded = body
    }

    private func audioBlocks(_ body: Data) -> Data {
        struct Request: Decodable { let peer: String; let windows: [UInt64] }
        guard let request = try? JSONDecoder().decode(Request.self, from: body),
              !stopped, !request.windows.isEmpty, request.windows.count <= 8,
              audioEnabled(), screenRecordingAllowed(), peerIsTrusted(request.peer) else {
            stopAudio()
            return Data()
        }
        var targets: [UInt64: (pids: Set<pid_t>, display: SCDisplay, systemWide: Bool)] = [:]
        for id in request.windows {
            if let ds = desktopSession, id == ds.windowID, ds.peer == request.peer,
               canLaunchDesktop(for: request.peer),
               let resolved = resolveDesktopDisplay(for: ds, in: audioDisplays) {
                let ownPID = ProcessInfo.processInfo.processIdentifier
                targets[ds.instance] = (pids: [ownPID], display: resolved.display, systemWide: true)
                continue
            }
            guard let surface = windows[id], currentPolicy.shares(surface.app.id),
                  let owner = surface.window.owningApplication, owner.processID == surface.pid,
                  let recorded = processes[surface.pid],
                  (recorded.id == surface.instance || adoptedWindows[surface.window.windowID] != nil),
                  let process = NSRunningApplication(processIdentifier: surface.pid),
                  process.launchDate == recorded.launchDate,
                  let display = audioDisplays.first(where: { $0.frame.intersects(surface.window.frame) })
            else { continue }
            var entry = targets[surface.instance] ?? (pids: [], display: display, systemWide: false)
            entry.pids.insert(owner.processID)
            targets[surface.instance] = entry
        }
        for id in Array(audioStreams.keys) {
            if targets[id] == nil
                || audioTargetPIDs[id] != targets[id]?.pids
                || audioStreams[id]?.retryAfter.map({ $0 <= .now }) == true {
                audioStreams.removeValue(forKey: id)?.stop()
                audioTargetPIDs.removeValue(forKey: id)
            }
        }
        var bytes = Data()
        for (id, target) in targets {
            guard let capture = audioStreams[id] else {
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let excludedApps = target.systemWide
                    ? shareableApplications.filter { $0.processID == ownPID }
                    : shareableApplications.filter { !target.pids.contains($0.processID) }
                let capture = AppAudioCapture(display: target.display, excludingApplications: excludedApps, ready: audioReady)
                audioStreams[id] = capture
                audioTargetPIDs[id] = target.pids
                Task { await capture.start() }
                continue
            }
            for (pts, block) in capture.take() {
                var instance = id.littleEndian
                withUnsafeBytes(of: &instance) { bytes.append(contentsOf: $0) }
                var mediaUs = pts.littleEndian
                withUnsafeBytes(of: &mediaUs) { bytes.append(contentsOf: $0) }
                bytes.append(block)
            }
        }
        return bytes
    }

    /// Renders a distinct SRA-branded Remote Desktop icon (deep indigo-blue squircle with desktop frame,
    /// menu bar, and miniature Dock) so it never collides visually with macOS's built-in Screen Sharing.app.
    private nonisolated static func remoteDesktopIcon() -> NSImage {
        let size = NSSize(width: 128, height: 128)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return image }

        let bounds = CGRect(origin: .zero, size: size)
        let outer = bounds.insetBy(dx: 8, dy: 8)
        let squircle = CGPath(roundedRect: outer, cornerWidth: 26, cornerHeight: 26, transform: nil)

        ctx.saveGState()
        ctx.addPath(squircle)
        ctx.clip()
        let space = CGColorSpaceCreateDeviceRGB()
        if let bgGradient = CGGradient(
            colorsSpace: space,
            colors: [
                NSColor(calibratedRed: 0.14, green: 0.24, blue: 0.68, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.25, green: 0.45, blue: 0.96, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.09, green: 0.14, blue: 0.36, alpha: 1).cgColor,
            ] as CFArray,
            locations: [0.0, 0.45, 1.0]
        ) {
            ctx.drawLinearGradient(bgGradient, start: CGPoint(x: 16, y: 120), end: CGPoint(x: 112, y: 8), options: [])
        }
        // Subtle inner highlight border
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.22).cgColor)
        ctx.setLineWidth(2)
        ctx.addPath(squircle)
        ctx.strokePath()
        ctx.restoreGState()

        // Desktop display bezel
        let screenRect = CGRect(x: 24, y: 42, width: 80, height: 54)
        let screenPath = CGPath(roundedRect: screenRect, cornerWidth: 9, cornerHeight: 9, transform: nil)
        ctx.saveGState()
        ctx.addPath(screenPath)
        ctx.clip()
        if let wallpaper = CGGradient(
            colorsSpace: space,
            colors: [
                NSColor(calibratedRed: 0.42, green: 0.78, blue: 1.0, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.23, green: 0.49, blue: 0.94, alpha: 1).cgColor,
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(wallpaper, start: CGPoint(x: 24, y: 96), end: CGPoint(x: 104, y: 42), options: [])
        }
        // Top menu bar strip
        ctx.setFillColor(NSColor(white: 1, alpha: 0.85).cgColor)
        ctx.fill(CGRect(x: screenRect.minX, y: screenRect.maxY - 7, width: screenRect.width, height: 7))
        // Miniature floating window inside desktop
        let miniWin = CGRect(x: 36, y: 56, width: 42, height: 26)
        ctx.setFillColor(NSColor(white: 1, alpha: 0.94).cgColor)
        ctx.addPath(CGPath(roundedRect: miniWin, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.fillPath()
        // Miniature Dock bar at bottom of desktop
        let dockRect = CGRect(x: 40, y: 45, width: 48, height: 6)
        ctx.setFillColor(NSColor(white: 1, alpha: 0.72).cgColor)
        ctx.addPath(CGPath(roundedRect: dockRect, cornerWidth: 3, cornerHeight: 3, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()

        // Crisp white bezel outline
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.92).cgColor)
        ctx.setLineWidth(3)
        ctx.addPath(screenPath)
        ctx.strokePath()

        // Monitor stand neck & base
        ctx.setFillColor(NSColor(white: 1, alpha: 0.9).cgColor)
        ctx.fill(CGRect(x: 57, y: 31, width: 14, height: 10))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 44, y: 27, width: 40, height: 5), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
        ctx.fillPath()

        return image
    }

    private nonisolated static func catalog(from snapshot: [InstalledApp], existingIcons: [String: Data],
                                            includeRemoteDesktop: Bool = false) -> (Data?, [String: Data]) {
        var icons: [String: Data] = [:]
        var iconBudget = 1024 * 1024
        var prefixEntries: [[String: Any]] = []
        if includeRemoteDesktop {
            var builtInEntry: [String: Any] = [
                "app": ["value": RemoteApp.remoteDesktopID],
                "name": String(localized: "Remote Desktop"),
            ]
            if let desktopIcon = existingIcons[RemoteApp.remoteDesktopID] ?? iconData(remoteDesktopIcon()),
               desktopIcon.count <= 16384 {
                icons[RemoteApp.remoteDesktopID] = desktopIcon
                if desktopIcon.count <= iconBudget {
                    builtInEntry["icon_png"] = [UInt8](desktopIcon)
                    iconBudget -= desktopIcon.count
                }
            }
            prefixEntries.append(builtInEntry)
        }
        let installedEntries: [[String: Any]] = snapshot.compactMap { app in
            guard app.launchURL != nil else { return nil }
            var value: [String: Any] = ["app": ["value": app.id], "name": app.name]
            if !app.fileExtensions.isEmpty {
                value["file_extensions"] = app.fileExtensions
            }
            if !app.contentTypes.isEmpty {
                value["content_types"] = app.contentTypes
            }
            if let icon = existingIcons[app.id] ?? iconData(app.icon), icon.count <= 16384 {
                icons[app.id] = icon
                if icon.count <= iconBudget {
                    value["icon_png"] = [UInt8](icon)
                    iconBudget -= icon.count
                }
            }
            return value
        }
        let catalog = prefixEntries + installedEntries
        return (try? JSONSerialization.data(withJSONObject: catalog), icons)
    }

    func launch(_ body: Data, open: (URL, NSWorkspace.OpenConfiguration) async throws -> NSRunningApplication = {
        try await NSWorkspace.shared.openApplication(at: $0, configuration: $1)
    }) async -> Data? {
        struct Launch: Decodable { let value: String; let peer: String }
        StageDiagnostics.record(.host, .launchRequest)
        var result: StageDiagnostics.Detail = .malformed
        defer { StageDiagnostics.record(.host, .launchResult, result) }
        guard let payload = try? JSONDecoder().decode(Launch.self, from: body) else { return nil }
        if payload.value == RemoteApp.remoteDesktopID {
            result = .policy
            guard canLaunchDesktop(for: payload.peer) else { return nil }
            result = .permission
            guard screenRecordingAllowed() else { return Data(#""screen_recording_denied""#.utf8) }
            let vBounds = await ensureDesktopVirtualDisplay()
            guard canLaunchDesktop(for: payload.peer), connectedPeers.contains(payload.peer) else {
                desktopVirtualDisplay.setEnabled(false)
                return nil
            }
            if let previous = desktopSession {
                windowCaptures.stop(window: previous.windowID)
                captureDisplayIDs.removeValue(forKey: previous.windowID)
                captureExcludedIDs.removeValue(forKey: previous.windowID)
                displayFilters.removeValue(forKey: previous.windowID)
                audioStreams.removeValue(forKey: previous.instance)?.stop()
                audioTargetPIDs.removeValue(forKey: previous.instance)
            }
            nextID += 1
            let instance = nextID
            guard let wid = Self.windowID(DesktopSession.syntheticNativeWindowID, instance: instance) else {
                return nil
            }
            let initialTarget: DesktopDisplayTarget = vBounds != nil ? .virtual : .physical(CGMainDisplayID())
            desktopSession = DesktopSession(instance: instance, windowID: wid, peer: payload.peer,
                                            target: initialTarget, dynamicResolution: true)
            desktopDisplayFilter = nil
            lastDesktopDisplayScan = nil
            syncDesktopBackdrop()
            if initialTarget == .virtual {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard let self, self.desktopSession?.windowID == wid,
                          self.desktopSession?.target == .virtual else { return }
                    _ = self.gatherPhysicalWindowsToVirtualDisplay(exitFullScreen: false)
                }
            }
            result = .ok
            return try? JSONSerialization.data(withJSONObject: [
                "instance": instance,
                "new_instance": true,
                "created_windows": [wid],
            ])
        }
        result = .policy
        guard canLaunch(payload.value, for: payload.peer) else { return nil }
        result = .permission
        guard screenRecordingAllowed() else { return Data(#""screen_recording_denied""#.utf8) }
        result = .unavailable
        guard let app = catalogApp(id: payload.value),
              let url = app.launchURL else { return nil }
        if let failure = await virtualDisplayLaunchFailure() {
            result = .virtual_display
            return failure
        }
        let placementEpoch = virtualDisplay.placementEpoch
        guard launchingApps.insert(app.id).inserted else { return nil }
        defer { launchingApps.remove(app.id) }
        let started = CFAbsoluteTimeGetCurrent()
        guard let before = LaunchWindows.snapshot(for: app) else { return nil }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        configuration.promptsUserIfNeeded = false
        result = .policy
        guard canLaunch(app.id, for: payload.peer) else { return nil }
        result = .workspace
        guard let returned = try? await open(url, configuration) else { return nil }
        result = .identity
        func validNewProcess() -> LaunchIdentity? {
            guard let identity = LaunchIdentity(returned),
                  identity.bundle == app.bundleID, identity.path == url,
                  before.processes[identity.pid] == nil else { return nil }
            return identity
        }

        // Only the warm launch path needs to detect a process handoff. A
        // forwarding process may exit before its replacement window exists.
        if !before.processes.isEmpty {
            var last: LaunchWindows.Match?
            var current = before
            for delay in [40, 60, 90, 120, 160, 200, 240, 300] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return nil }
                guard canLaunch(app.id, for: payload.peer), connectedPeers.contains(payload.peer),
                      virtualDisplay.placementEpoch == placementEpoch,
                      let snapshot = LaunchWindows.snapshot(for: app) else { return nil }
                current = snapshot
                if let fresh = validNewProcess(), snapshot.visible.values.contains(fresh.pid) { break }
                let candidate = snapshot.newWindow(since: before)
                if let candidate, last == candidate,
                   returned.isTerminated || LaunchIdentity(returned) == candidate.owner,
                   !LaunchWindows.localAction(since: started),
                   let process = NSRunningApplication(processIdentifier: candidate.owner.pid),
                   LaunchIdentity(process) == candidate.owner, let instance = instanceID(for: process),
                   let id = Self.windowID(candidate.window, instance: instance) {
                    launchedWindows[id] = OwnedLaunch(app: app.id, peer: payload.peer, identity: candidate.owner,
                                                       canQuit: false, placementEpoch: placementEpoch)
                    launchDiagnostics[candidate.owner.pid] = (.now.advanced(by: .seconds(10)), .now)
                    result = .window_handoff
                    return try? JSONSerialization.data(withJSONObject: [
                        "instance": instance, "new_instance": false, "created_windows": [id]
                    ])
                }
                last = candidate
            }
            if validNewProcess() == nil {
                // A single-instance app may merely reveal an old window.
                let owners = Set(current.visible.values)
                guard !owners.isEmpty else { return nil }
                guard currentPolicy.allowsOpenWindow(appID: app.id, authenticatedPeerID: payload.peer) else {
                    result = .existing_window_access_required
                    return Data(#""existing_window_access_required""#.utf8)
                }
                let pid = owners.contains(returned.processIdentifier) ? returned.processIdentifier
                    : (owners.count == 1 ? owners.first : nil)
                guard let pid, let identity = current.processes[pid], before.processes[pid] == identity,
                      let process = NSRunningApplication(processIdentifier: pid),
                      LaunchIdentity(process) == identity, let instance = instanceID(for: process) else { return nil }
                result = .ok
                return try? JSONSerialization.data(withJSONObject: [
                    "instance": instance, "new_instance": false, "created_windows": []
                ])
            }
        }

        guard let identity = validNewProcess(), let instance = instanceID(for: returned) else { return nil }
        guard canLaunch(app.id, for: payload.peer) else {
            result = .policy
            returned.terminate()
            return nil
        }
        ownedLaunches[instance] = OwnedLaunch(app: app.id, peer: payload.peer, identity: identity,
                                             canQuit: true, placementEpoch: placementEpoch)
        let now = ContinuousClock.now
        launchDiagnostics[identity.pid] = (now.advanced(by: .seconds(10)), now)
        result = .ok
        return try? JSONSerialization.data(withJSONObject: ["instance": instance, "new_instance": true, "created_windows": []])
    }

    func isInstanceRunning(_ id: UInt64) -> Bool {
        if let ds = desktopSession, ds.instance == id,
           connectedPeers.contains(ds.peer), canLaunchDesktop(for: ds.peer) {
            return true
        }
        return processes.contains { pid, instance in
            instance.id == id && NSRunningApplication(processIdentifier: pid)?.launchDate == instance.launchDate
        }
    }

    func quitOwned(_ body: Data) -> Bool {
        struct Request: Decodable { let instance: UInt64; let app: String; let peer: String }
        guard let request = try? JSONDecoder().decode(Request.self, from: body) else { return false }
        StageDiagnostics.record(.host, .quitRequest)
        if request.app == RemoteApp.remoteDesktopID {
            guard let ds = desktopSession, ds.instance == request.instance, ds.peer == request.peer else {
                return false
            }
            stopDesktopSession()
            return true
        }
        guard canLaunch(request.app, for: request.peer) else { return false }
        if let owned = ownedLaunches[request.instance],
           owned.peer == request.peer, owned.app == request.app,
           let process = NSRunningApplication(processIdentifier: owned.identity.pid),
           Self.matchesQuitTarget(owned.identity, current: LaunchIdentity(process)) {
            return terminateProcessReliably(process)
        }
        if let surface = windows.values.first(where: { $0.instance == request.instance && $0.app.id == request.app }),
           let process = NSRunningApplication(processIdentifier: surface.pid),
           let launchDate = process.launchDate,
           launchDate == processes[surface.pid]?.launchDate {
            return terminateProcessReliably(process)
        }
        // Fallback for windowless apps (e.g. Preview or an app whose windows were already closed)
        // that are still tracked in `processes` under this instance ID.
        if let expectedURL = catalogApp(id: request.app)?.url,
           let entry = processes.first(where: { $0.value.id == request.instance }),
           let process = NSRunningApplication(processIdentifier: entry.key),
           process.launchDate == entry.value.launchDate,
           process.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == expectedURL {
            return terminateProcessReliably(process)
        }
        return false
    }

    private func terminateProcessReliably(_ process: NSRunningApplication) -> Bool {
        let pid = process.processIdentifier
        let identity = LaunchIdentity(process)
        let beforeWindows = Self.onScreenWindowIDs(for: pid)
        var requested = process.terminate()
        if !requested && !process.isTerminated {
            requested = process.forceTerminate()
        }
        if let identity, !process.isTerminated {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1_200))
                guard let current = NSRunningApplication(processIdentifier: pid),
                      !current.isTerminated,
                      Self.matchesQuitTarget(identity, current: LaunchIdentity(current)) else { return }
                // Only force-terminate if the app did NOT pop up a new save/confirmation sheet or dialog.
                let afterWindows = Self.onScreenWindowIDs(for: pid)
                if afterWindows.isSubset(of: beforeWindows) {
                    _ = current.forceTerminate()
                }
            }
        }
        return requested || process.isTerminated
    }

    private static func onScreenWindowIDs(for pid: pid_t) -> Set<CGWindowID> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var ids: Set<CGWindowID> = []
        for entry in list {
            guard let owner = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner == pid,
                  let wid = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            ids.insert(wid)
        }
        return ids
    }

    static func matchesQuitTarget(_ owned: LaunchIdentity, current: LaunchIdentity?) -> Bool {
        owned == current
    }

    func openFile(_ body: Data) async -> Data? {
        struct OpenFile: Decodable {
            let transfer_id: UInt64
            let name: String
            let path: String
            let app: String
            let window: UInt64?
            let drop_x: Double?
            let drop_y: Double?
            let action: String
            let peer: String
        }
        guard let payload = try? JSONDecoder().decode(OpenFile.self, from: body),
              canOpenFile(payload.app, for: payload.peer) else { return nil }
        guard screenRecordingAllowed() else { return Data(#""screen_recording_denied""#.utf8) }
        guard let fileURL = validatedStagedFileURL(payload.path),
              let app = catalogApp(id: payload.app),
              let appURL = app.launchURL else { return nil }

        let targetSurface = payload.action == "drop_on_window"
            ? payload.window.flatMap { windows[$0] }.flatMap { $0.app.id == app.id ? $0 : nil }
            : nil
        let createsNewInstance = targetSurface == nil
        if createsNewInstance, let failure = await virtualDisplayLaunchFailure() { return failure }
        let placementEpoch = virtualDisplay.placementEpoch
        let existing = Set(NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).map(\.processIdentifier))

        let process: NSRunningApplication?
        if let fileOpener {
            process = await fileOpener(fileURL, appURL, createsNewInstance)
        } else {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.createsNewApplicationInstance = createsNewInstance
            configuration.promptsUserIfNeeded = false
            process = try? await NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: configuration)
        }

        if let targetSurface {
            guard process != nil, canOpenFile(app.id, for: payload.peer) else { return nil }
            return try? JSONSerialization.data(withJSONObject: [
                "instance": targetSurface.instance,
                "new_instance": false,
                "created_windows": [],
            ])
        }

        guard let process,
              process.bundleIdentifier == app.bundleID,
              process.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == appURL,
              let instance = instanceID(for: process) else { return nil }
        let isNewInstance = !existing.contains(process.processIdentifier)
        if placementEpoch != nil && !isNewInstance { return nil }
        guard canOpenFile(app.id, for: payload.peer) else {
            if isNewInstance { process.terminate() }
            return nil
        }
        if isNewInstance, let identity = LaunchIdentity(process) {
            ownedLaunches[instance] = OwnedLaunch(app: app.id, peer: payload.peer, identity: identity,
                                                 canQuit: false, placementEpoch: placementEpoch)
        }
        return try? JSONSerialization.data(withJSONObject: [
            "instance": instance,
            "new_instance": true,
            "created_windows": [],
        ])
    }

    private func validatedStagedFileURL(_ rawPath: String) -> URL? {
        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("sra-file-transfers")
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let fileURL = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = stagingRoot.path.hasSuffix("/") ? stagingRoot.path : stagingRoot.path + "/"
        guard fileURL.path.hasPrefix(rootPrefix),
              let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            return nil
        }
        return fileURL
    }

    private func canLaunch(_ app: String, for peer: String) -> Bool {
        !stopped && peerIsTrusted(peer) && currentPolicy.shares(app)
    }

    private func canOpenFile(_ app: String, for peer: String) -> Bool {
        canLaunch(app, for: peer) && currentPolicy.allowsFiles(for: peer)
    }

    func catalogApp(id: String) -> InstalledApp? {
        catalogApps?.first { $0.id == id && $0.launchURL != nil }
    }

    private func instanceID(for process: NSRunningApplication) -> UInt64? {
        guard let date = process.launchDate else { return nil }
        let pid = process.processIdentifier
        if let existing = processes[pid], existing.launchDate == date { return existing.id }
        nextID += 1
        processes[pid] = (nextID, date)
        return nextID
    }

    static func windowID(_ native: CGWindowID, instance: UInt64) -> UInt64? {
        guard let instance = UInt32(exactly: instance) else { return nil }
        return UInt64(instance) << 32 | UInt64(native)
    }

    nonisolated static func windowCandidateRejection(layer: Int, frame: CGRect, onScreen: Bool, active: Bool) -> String? {
        guard layer == 0 else { return "layer" }
        guard frame.width >= 100, frame.height >= 60 else { return "size" }
        guard onScreen || active else { return "offscreen_inactive" }
        return nil
    }

    private func listWindows() async -> Data? {
        let now = ContinuousClock.now
        // Fast path: when only a full Remote Desktop session is active (no seamless single-app windows),
        // avoid hammering SCShareableContent every 100ms on MainActor so 60 FPS desktop capture stays silky-smooth.
        if let ds = desktopSession, windows.isEmpty, ownedLaunches.isEmpty, launchDiagnostics.isEmpty,
           !audioDisplays.isEmpty,
           lastDesktopDisplayScan.map({ $0.duration(to: now) < .seconds(1) }) == true,
           connectedPeers.contains(ds.peer), canLaunchDesktop(for: ds.peer),
           let resolved = resolveDesktopDisplay(for: ds, in: audioDisplays) {
            let rect = resolved.display.frame
            let entry: [[String: Any]] = [[
                "app": ["value": RemoteApp.remoteDesktopID],
                "window": [
                    "window": ["value": ds.windowID],
                    "instance": ["value": ds.instance],
                    "parent": NSNull(),
                    "can_quit": true,
                    "title": resolved.title,
                    "bounds": [
                        "x": Int(rect.minX),
                        "y": Int(rect.minY),
                        "width": Int(rect.width),
                        "height": Int(rect.height),
                    ],
                ],
            ]]
            return try? JSONSerialization.data(withJSONObject: entry)
        }
        launchDiagnostics = launchDiagnostics.filter { $0.value.until > now }
        let report = Set(launchDiagnostics.compactMap { $0.value.next <= now ? $0.key : nil })
        for pid in report { launchDiagnostics[pid]?.next = now.advanced(by: .seconds(1)) }
        let content: SCShareableContent?
        if !stopped, screenRecordingAllowed() {
            do {
                content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            } catch {
                if !report.isEmpty {
                    StageDiagnostics.record(.host, .windowEnumerationError, code: (error as NSError).code)
                }
                content = nil
            }
        } else {
            if !report.isEmpty {
                StageDiagnostics.record(.host, .windowEnumerationError, .recording_or_stopped)
            }
            content = nil
        }
        guard let content, !stopped else {
            windows.removeAll()
            windowGrace = .init()
            windowCaptures.retain(windows: [])
            audioDisplays.removeAll()
            shareableWindows.removeAll()
            shareableApplications.removeAll()
            captureDisplayIDs.removeAll()
            captureExcludedIDs.removeAll()
            compositedChildIDs.removeAll()
            stopAudio()
            return Data("[]".utf8)
        }
        audioDisplays = content.displays
        shareableWindows = content.windows
        shareableApplications = content.applications
        lastDesktopDisplayScan = now
        if !connectedPeers.isEmpty {
            let onScreenIDs = Set(content.windows.filter(\.isOnScreen).map(\.windowID))
            // Drop windows that were closed/hidden after the peer connected so reopening them moves them
            // onto the virtual display even if macOS reuses the same CGWindowID.
            preexistingWindowIDs.formIntersection(onScreenIDs)
            // A virtual display can disappear after sleep or a mode change.
            if virtualDisplay.enabled, nextDisplayRecovery.map({ now >= $0 }) ?? true,
               virtualDisplay.bounds == nil {
                startVirtualDisplayCreation()
            }
        }
        let catalog = Dictionary(grouping: catalogApps ?? model?.installed ?? [], by: \.bundleID)
        var next: [UInt64: Surface] = [:]
        var nextComposited: [UInt64: Set<CGWindowID>] = [:]
        var catalogEntries: [[String: Any]] = []
        func isFullyOnSingleDisplay(_ frame: CGRect) -> Bool {
            guard let display = bestDisplay(for: frame),
                  let clamped = Self.clampedSourceRect(windowFrame: frame, displayFrame: display.frame) else { return false }
            return clamped.width >= frame.width - 4 && clamped.height >= frame.height - 4
        }
        // Sort titled & larger windows first so SCShareableContent's front-to-back order never visits an untitled
        // overlay (such as Chromium's omnibox dropdown or a modal sheet) before its parent main window.
        let orderedLayer0 = content.windows.sorted { a, b in
            let aTitled = !(a.title ?? "").isEmpty
            let bTitled = !(b.title ?? "").isEmpty
            if aTitled != bTitled { return aTitled }
            return (a.frame.width * a.frame.height) > (b.frame.width * b.frame.height)
        }
        for window in orderedLayer0 {
            let pid = window.owningApplication?.processID
            func reportCandidate(_ reason: String) {
                guard let pid, report.contains(pid) else { return }
                StageDiagnostics.record(.host, .windowCandidate, .init(sanitizing: reason))
            }
            if let reason = Self.windowCandidateRejection(layer: window.windowLayer, frame: window.frame,
                                                          onScreen: window.isOnScreen, active: window.isActive) {
                reportCandidate(reason)
                continue
            }
            guard let owner = window.owningApplication, let candidates = catalog[owner.bundleIdentifier],
                  let process = NSRunningApplication(processIdentifier: owner.processID),
                  let url = process.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
                  candidates.contains(where: { $0.url == url }) else { reportCandidate("other_app"); continue }
            guard let app = candidates.first(where: { $0.url == url && currentPolicy.shares($0.id) }),
                  app.launchURL != nil else { reportCandidate("sharing_policy"); continue }
            guard let instance = instanceID(for: process),
                  let id = Self.windowID(window.windowID, instance: instance) else { reportCandidate("process_identity"); continue }
            let sheetParent = launchedWindows[id] == nil && (window.title ?? "").isEmpty ? next.values.first {
                $0.pid == owner.processID && $0.window.windowLayer == 0 && $0.parentID == nil
                    && ($0.window.frame.width > window.frame.width + 4 || $0.window.frame.height > window.frame.height + 4)
                    && $0.window.frame.intersects(window.frame)
            } : nil
            if let sheetParent, sheetParent.window.frame.contains(window.frame),
               isFullyOnSingleDisplay(sheetParent.window.frame) {
                nextComposited[sheetParent.id, default: []].insert(window.windowID)
                continue
            }
            let surface = Surface(id: id, instance: instance, app: app, pid: owner.processID, window: window,
                                  parentID: sheetParent?.id)
            next[id] = surface
            if report.contains(owner.processID) { StageDiagnostics.record(.host, .windowCandidate, .eligible, window: id) }
            let rect = window.frame
            let parentValue: Any = sheetParent.map { ["value": $0.id] as Any } ?? NSNull()
            catalogEntries.append(["app": ["value": app.id], "window": [
                "window": ["value": id], "instance": ["value": instance],
                "parent": parentValue,
                "title": window.title ?? app.name, "bounds": [
                    "x": Int(rect.minX), "y": Int(rect.minY), "width": Int(rect.width), "height": Int(rect.height)
                ]
            ]])
        }
        // Adopt newly opened OAuth/default-browser windows or shared-app windows that appear on the virtual display
        // (e.g. Qoder launching the user's browser for login) so the client can see and interact with them.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let backdropIDs = desktopBackdrop.windowIDs
        let includedNativeIDs = Set(next.values.map(\.window.windowID)).union(nextComposited.values.flatMap { $0 })
        if !connectedPeers.isEmpty,
           let ownerParent = next.values.filter({ ownedLaunches[$0.instance] != nil && $0.window.windowLayer == 0 })
               .max(by: { $0.instance < $1.instance })
               ?? next.values.filter({ $0.window.windowLayer == 0 && $0.parentID == nil }).max(by: { $0.instance < $1.instance }) {
            let defaultBrowserURL = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)?.resolvingSymlinksInPath().standardizedFileURL
            for window in orderedLayer0 {
                guard window.windowLayer == 0, window.isOnScreen,
                      window.frame.width >= 100, window.frame.height >= 60,
                      !includedNativeIDs.contains(window.windowID),
                      !preexistingWindowIDs.contains(window.windowID),
                      !backdropIDs.contains(window.windowID),
                      let owner = window.owningApplication, owner.processID != ownPID,
                      let process = NSRunningApplication(processIdentifier: owner.processID),
                      let url = process.bundleURL?.resolvingSymlinksInPath().standardizedFileURL else { continue }
                let isDefaultBrowser = defaultBrowserURL != nil && url == defaultBrowserURL
                let onVirtual = virtualDisplay.bounds?.intersects(window.frame) == true
                let isSharedApp = (catalog[owner.bundleIdentifier] ?? []).contains { $0.url == url && currentPolicy.shares($0.id) }
                guard isDefaultBrowser || (onVirtual && isSharedApp) else { continue }
                let adopted = adoptedWindows[window.windowID] ?? (ownerParent.app, ownerParent.instance)
                guard (ownedLaunches[adopted.instance] != nil || next.values.contains(where: { $0.instance == adopted.instance })),
                      let id = Self.windowID(window.windowID, instance: adopted.instance),
                      next[id] == nil else { continue }
                _ = instanceID(for: process) // Record launchDate so focus/input checks accept this PID.
                let sheetParent = (window.title ?? "").isEmpty ? next.values.first {
                    $0.pid == owner.processID && $0.window.windowLayer == 0 && $0.parentID == nil
                        && ($0.window.frame.width > window.frame.width + 4 || $0.window.frame.height > window.frame.height + 4)
                        && $0.window.frame.intersects(window.frame)
                } : nil
                if let sheetParent, sheetParent.window.frame.contains(window.frame),
                   isFullyOnSingleDisplay(sheetParent.window.frame) {
                    nextComposited[sheetParent.id, default: []].insert(window.windowID)
                    continue
                }
                let surface = Surface(id: id, instance: adopted.instance, app: adopted.app, pid: owner.processID,
                                      window: window, parentID: sheetParent?.id)
                adoptedWindows[window.windowID] = adopted
                next[id] = surface
                let rect = window.frame
                let parentValue: Any = sheetParent.map { ["value": $0.id] as Any } ?? NSNull()
                catalogEntries.append(["app": ["value": adopted.app.id], "window": [
                    "window": ["value": id], "instance": ["value": adopted.instance], "parent": parentValue,
                    "title": window.title ?? adopted.app.name, "bounds": [
                        "x": Int(rect.minX), "y": Int(rect.minY), "width": Int(rect.width), "height": Int(rect.height)
                    ]
                ]])
            }
        }
        let activeNativeIDs = Set(next.values.map(\.window.windowID))
        adoptedWindows = adoptedWindows.filter { activeNativeIDs.contains($0.key) }
        // Stream floating popovers / menus / sheets of already-shared layer-0 windows as independent child streams
        // so `includeChildWindows = false` removes macOS's system sharing pill while keeping popovers interactive.
        let maxPopoverLayer = min(400, Int(CGWindowLevelForKey(.draggingWindow)))
        let parentsByPID = Dictionary(grouping: next.values, by: \.pid)
        for window in content.windows {
            guard window.windowLayer > 0, window.windowLayer < maxPopoverLayer, window.isOnScreen,
                  let owner = window.owningApplication,
                  let parents = parentsByPID[owner.processID], !parents.isEmpty else { continue }
            let rect = window.frame
            if window.windowLayer >= 100 {
                guard rect.width >= 42, rect.height >= 22 else { continue }
            } else {
                guard rect.width >= 84, rect.height >= 48 else { continue }
            }
            let parent = parents.first(where: { $0.window.frame.intersects(rect) }) ?? parents[0]
            if window.windowLayer < 100 && parent.window.windowLayer == 0 && parent.parentID == nil
                && parent.window.frame.contains(rect) && isFullyOnSingleDisplay(parent.window.frame) {
                nextComposited[parent.id, default: []].insert(window.windowID)
                continue
            }
            guard let id = Self.windowID(window.windowID, instance: parent.instance),
                  next[id] == nil else { continue }
            let surface = Surface(id: id, instance: parent.instance, app: parent.app, pid: owner.processID,
                                  window: window, parentID: parent.id)
            next[id] = surface
            catalogEntries.append(["app": ["value": parent.app.id], "window": [
                "window": ["value": id], "instance": ["value": parent.instance], "parent": ["value": parent.id],
                "title": window.title ?? parent.app.name, "bounds": [
                    "x": Int(rect.minX), "y": Int(rect.minY), "width": Int(rect.width), "height": Int(rect.height)
                ]
            ]])
        }
        if !report.isEmpty {
            let seen = Set(content.windows.map(\.windowID))
            let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            for entry in all {
                guard let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, report.contains(pid),
                      let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                      !seen.contains(id) else { continue }
                StageDiagnostics.record(.host, .windowCandidate, .not_in_sc)
            }
            for pid in report {
                let owned = content.windows.filter { $0.owningApplication?.processID == pid }
                StageDiagnostics.record(.host, .windowEnumeration, count: owned.count)
            }
        }
        let held = windowGrace.reconcile(previous: windows, current: Set(next.keys), now: .now) { surface in
            guard surface.parentID == nil, surface.window.windowLayer == 0,
                  !connectedPeers.isEmpty, currentPolicy.shares(surface.app.id),
                  let process = NSRunningApplication(processIdentifier: surface.pid),
                  let recorded = processes[surface.pid], process.launchDate == recorded.launchDate,
                  let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, surface.window.windowID)
                    as? [[String: Any]],
                  (info.first?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == surface.pid
            else { return false }
            if let owned = ownedLaunches[surface.instance] {
                return connectedPeers.contains(owned.peer) && canLaunch(owned.app, for: owned.peer)
            }
            return recorded.id == surface.instance
        }
        for surface in held {
            // Rust still sees this ID, so it won't cancel held input on removal.
            // A mouse-up arriving during the gap cannot target a missing surface.
            if inputTarget?.windowID == surface.window.windowID { releaseInput() }
            let rect = surface.window.frame
            catalogEntries.append(["app": ["value": surface.app.id], "window": [
                "window": ["value": surface.id], "instance": ["value": surface.instance],
                "parent": NSNull(), "title": surface.window.title ?? surface.app.name,
                "bounds": ["x": Int(rect.minX), "y": Int(rect.minY),
                           "width": Int(rect.width), "height": Int(rect.height)]
            ]])
        }
        launchedWindows = launchedWindows.filter { id, launch in
            processes[launch.identity.pid]?.launchDate == launch.identity.launchedAt &&
                (next[id] != nil || (windows[id] == nil && Self.liveWindowBounds(windowID: CGWindowID(truncatingIfNeeded: id)) != nil))
        }
        if let ds = desktopSession {
            if !connectedPeers.contains(ds.peer) || !canLaunchDesktop(for: ds.peer) {
                stopDesktopSession()
            } else if let resolved = resolveDesktopDisplay(for: ds, in: content.displays) {
                let rect = resolved.display.frame
                catalogEntries.insert([
                    "app": ["value": RemoteApp.remoteDesktopID],
                    "window": [
                        "window": ["value": ds.windowID],
                        "instance": ["value": ds.instance],
                        "parent": NSNull(),
                        "can_quit": true,
                        "title": resolved.title,
                        "bounds": [
                            "x": Int(rect.minX),
                            "y": Int(rect.minY),
                            "width": Int(rect.width),
                            "height": Int(rect.height),
                        ],
                    ],
                ], at: 0)
            }
        }
        let retainedCaptureIDs = Set(next.keys).union(desktopSession.map { [$0.windowID] } ?? [])
        windows = next
        placements = placements.filter { next[$0.key] != nil }
        compositedChildIDs = nextComposited
        sessionPolicyLogged.formIntersection(next.keys)
        screenshotFailureAt = screenshotFailureAt.filter { retainedCaptureIDs.contains($0.key) }
        windowCaptures.retain(windows: retainedCaptureIDs)
        captureDisplayIDs = captureDisplayIDs.filter { retainedCaptureIDs.contains($0.key) }
        captureExcludedIDs = captureExcludedIDs.filter { retainedCaptureIDs.contains($0.key) }
        syncDesktopBackdrop()
        processes = processes.filter { pid, value in
            NSRunningApplication(processIdentifier: pid)?.launchDate == value.launchDate
        }
        ownedLaunches = ownedLaunches.filter { instance, owned in processes[owned.identity.pid]?.id == instance }
        return try? JSONSerialization.data(withJSONObject: catalogEntries)
    }

    private func draggingSharedWindow(_ surface: Surface) -> Bool {
        buttons & 1 != 0 && inputTarget?.windowID == surface.window.windowID &&
            windows[surface.id]?.pid == surface.pid
    }

    // Enumeration includes windows later rejected by the Rust session policy.
    // Only a capture of a shared top-level window may initiate a move.
    private func placeCapturedWindow(_ surface: Surface, frame: CGRect) -> Bool {
        guard virtualDisplay.enabled, !connectedPeers.isEmpty, surface.parentID == nil,
              surface.window.windowLayer == 0, !draggingSharedWindow(surface) else { return false }
        let now = ContinuousClock.now
        guard placements[surface.id, default: .init()].begin(at: now),
              !HostLocalInput.isActive(), accessibilityAllowed(),
              let process = NSRunningApplication(processIdentifier: surface.pid),
              !process.isTerminated, let recorded = processes[surface.pid],
              process.launchDate == recorded.launchDate else { return false }
        let owned = launchedWindows[surface.id] ?? ownedLaunches[surface.instance]
        let isOwner = owned.map { launch in
            connectedPeers.contains(launch.peer) && canLaunch(launch.app, for: launch.peer) &&
                (launch.identity == LaunchIdentity(process) ||
                 adoptedWindows[surface.window.windowID]?.instance == surface.instance)
        } ?? false
        let existing = recorded.id == surface.instance && connectedPeers.contains { peer in
            currentPolicy.allowsOpenWindow(appID: surface.app.id, authenticatedPeerID: peer) && peerIsTrusted(peer)
        }
        guard existing || isOwner, virtualDisplay.bounds != nil else { return false }
        let id = surface.id
        var moved = false
        let placed = virtualDisplay.placeWindow(frame, launchEpoch: owned?.placementEpoch,
                                               ownerConnected: isOwner || existing, allowed: true,
                                               existingAuthorized: existing) { destination in
            let app = AXUIElementCreateApplication(surface.pid)
            var origin = destination
            placements[id]?.attempted(at: now)
            let attempt = placements[id]?.attempts ?? 1
            guard let window = accessibilityWindow(surface, in: app),
                  (axAttribute(window, "AXFullScreen") as? Bool) != true,
                  (axAttribute(window, kAXMinimizedAttribute) as? Bool) != true,
                  let value = AXValueCreate(.cgPoint, &origin) else {
                if attempt == 1 || attempt == 4 {
                    StageDiagnostics.record(.host, .virtualWindowMove, .unavailable, window: id, count: attempt)
                }
                return
            }
            let result = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
            moved = result == .success
            if attempt == 1 || attempt == 4 {
                StageDiagnostics.record(.host, .virtualWindowMove, moved ? .accepted : .failed,
                                        window: id, code: Int(result.rawValue), count: attempt)
            }
        }
        if placed {
            if let state = placements[id], state.attempts > 0 {
                StageDiagnostics.record(.host, .virtualWindowMove, .ok, window: id, count: state.attempts)
            }
            placements[id]?.confirmed(at: now)
        }
        if moved {
            inputBoundsCachedAt = 0
            displayFilters.removeValue(forKey: id)
        }
        return moved
    }

    nonisolated static func clampedSourceRect(windowFrame: CGRect, displayFrame: CGRect) -> CGRect? {
        let intersection = windowFrame.intersection(displayFrame)
        guard !intersection.isNull, intersection.width >= 1, intersection.height >= 1 else { return nil }
        let x = max(0, floor(intersection.minX - displayFrame.minX))
        let y = max(0, floor(intersection.minY - displayFrame.minY))
        let maxWidth = displayFrame.width - x
        let maxHeight = displayFrame.height - y
        let width = min(ceil(intersection.maxX - displayFrame.minX) - x, maxWidth)
        let height = min(ceil(intersection.maxY - displayFrame.minY) - y, maxHeight)
        guard width >= 1, height >= 1 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func capture(_ body: Data) async -> Data? {
        guard let request = try? JSONDecoder().decode(WindowCaptureRequest.self, from: body) else { return Data() }
        let id = request.window
        if let ds = desktopSession, id == ds.windowID {
            return await captureDesktop(ds, request: request)
        }
        guard !stopped, screenRecordingAllowed(), let surface = windows[id],
              currentPolicy.shares(surface.app.id) else {
            windowCaptures.stop(window: id)
            captureDisplayIDs.removeValue(forKey: id)
            captureExcludedIDs.removeValue(forKey: id)
            return Data()
        }
        // Keep opaque backing for native NSMenu popovers (windowLayer >= 100) so CABackdropLayer does not
        // render transparent black, and strip their uniform corner matte; keep transparent for custom/child popovers.
        let isFloatingChild = surface.window.windowLayer > 0 || surface.parentID != nil
        let isNativeMenuPopover = surface.window.windowLayer >= 100
        let isCustomPopover = isFloatingChild && !isNativeMenuPopover
        let useZeroCopyVideo = request.allowVideo && !isFloatingChild && VideoToolboxCodec.isAvailable
        var liveFrame = Self.liveWindowBounds(windowID: surface.window.windowID) ?? surface.window.frame
        if placeCapturedWindow(surface, frame: liveFrame) {
            liveFrame = Self.liveWindowBounds(windowID: surface.window.windowID) ?? liveFrame
        }
        let filter: SCContentFilter
        let sourceRect: CGRect?
        let bestDisplay: SCDisplay? = !isFloatingChild ? bestDisplay(for: liveFrame) : nil
        if let display = bestDisplay,
           let clamped = Self.clampedSourceRect(windowFrame: liveFrame, displayFrame: display.frame),
           clamped.width >= liveFrame.width - 4 && clamped.height >= liveFrame.height - 4 {
            if !connectedPeers.isEmpty { desktopBackdrop.ensure(displayID: display.displayID) }
            // Use a display-scoped exclusion filter (style == .display) instead of desktopIndependentWindow or
            // display:includingWindows: (both style == .window), so macOS does not replace the window's traffic
            // lights with the [📺👤] per-window sharing pill.
            let backdropIDs = desktopBackdrop.windowIDs
            let displayFilter: SCContentFilter
            let excludedIDs: Set<CGWindowID>
            if let cached = displayFilters[id], cached.display == display.displayID,
               cached.target == surface.window.windowID, cached.backdrops == backdropIDs {
                displayFilter = cached.filter
                excludedIDs = cached.excluded
            } else {
                let keptChildren = compositedChildIDs[id] ?? []
                let excluded = shareableWindows.filter {
                    $0.windowID != surface.window.windowID
                        && !backdropIDs.contains($0.windowID)
                        && !keptChildren.contains($0.windowID)
                        && $0.frame.intersects(display.frame)
                }
                excludedIDs = Set(excluded.map(\.windowID))
                displayFilter = SCContentFilter(display: display, excludingWindows: excluded)
                if #available(macOS 14.2, *) { displayFilter.includeMenuBar = false }
                displayFilters[id] = DisplayFilter(display: display.displayID, target: surface.window.windowID,
                                                   backdrops: backdropIDs, excluded: excludedIDs, filter: displayFilter)
            }
            filter = displayFilter
            sourceRect = clamped
            if let previous = captureDisplayIDs[id], previous != display.displayID {
                windowCaptures.stop(window: id)
                captureExcludedIDs.removeValue(forKey: id)
            } else if let previousExcluded = captureExcludedIDs[id], previousExcluded != excludedIDs {
                windowCaptures.updateFilter(window: id, filter: displayFilter)
            }
            captureDisplayIDs[id] = display.displayID
            captureExcludedIDs[id] = excludedIDs
        } else {
            filter = SCContentFilter(desktopIndependentWindow: surface.window)
            sourceRect = nil
            if let previous = captureDisplayIDs[id], previous != nil {
                windowCaptures.stop(window: id)
                captureExcludedIDs.removeValue(forKey: id)
            }
            captureDisplayIDs.updateValue(nil, forKey: id)
        }
        let size = WindowCaptureSize(filter: filter, fallbackFrame: liveFrame, sourceRect: sourceRect,
                                     opaque: !isCustomPopover, useVideo: useZeroCopyVideo,
                                     stripOpaqueCorners: isNativeMenuPopover)
        let codec = self.videoCodec
        let frame = await windowCaptures.frame(window: id, size: size, refresh: request.refresh,
                                               bitratePercent: request.bitratePercent, makeSource: {
            ScreenCaptureFrameSource(filter: filter, window: id, videoCodec: useZeroCopyVideo ? codec : nil,
                                     frameReady: self.frameReady)
        }, screenshot: {
            do {
                let screenshotSize = WindowCaptureSize(width: size.width, height: size.height,
                                                       sourceRect: sourceRect, opaque: !isCustomPopover, useVideo: false,
                                                       stripOpaqueCorners: isNativeMenuPopover)
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: screenshotSize.configuration())
                let data = await Task.detached { Self.encode(image, stripOpaqueCorners: isNativeMenuPopover) }.value
                if data == nil { self.reportScreenshotFailure(window: id, reason: .rgba_conversion) }
                return data
            } catch {
                self.reportScreenshotFailure(window: id, reason: .failed, code: (error as NSError).code)
                return nil
            }
        })
        guard !stopped, screenRecordingAllowed(), currentPolicy.shares(surface.app.id),
              windows[id]?.instance == surface.instance else { return Data() }
        switch frame {
        case .frame(let data): return data
        case .unchanged: return request.legacy ? Data() : Data([0])
        case .unavailable, .failed: return Data()
        }
    }

    private func captureDesktop(_ ds: DesktopSession, request: WindowCaptureRequest) async -> Data? {
        let id = ds.windowID
        guard !stopped, screenRecordingAllowed(),
              connectedPeers.contains(ds.peer), canLaunchDesktop(for: ds.peer),
              let resolved = resolveDesktopDisplay(for: ds, in: audioDisplays) else {
            windowCaptures.stop(window: id)
            captureDisplayIDs.removeValue(forKey: id)
            captureExcludedIDs.removeValue(forKey: id)
            return Data()
        }
        let display = resolved.display
        let backdropIDs = resolved.isVirtual ? Set<CGWindowID>() : desktopBackdrop.windowIDs
        let filter: SCContentFilter
        let excludedIDs: Set<CGWindowID>
        if let cached = desktopDisplayFilter,
           cached.displayID == display.displayID,
           cached.excluded == backdropIDs {
            filter = cached.filter
            excludedIDs = cached.excluded
        } else {
            let excludedWindows = backdropIDs.isEmpty
                ? []
                : shareableWindows.filter { backdropIDs.contains($0.windowID) }
            excludedIDs = Set(excludedWindows.map(\.windowID))
            let created = SCContentFilter(display: display, excludingWindows: excludedWindows)
            if #available(macOS 14.2, *) { created.includeMenuBar = true }
            filter = created
            desktopDisplayFilter = DesktopFilterCache(displayID: display.displayID, excluded: excludedIDs, filter: created)
        }

        if let previous = captureDisplayIDs[id], previous != display.displayID {
            windowCaptures.stop(window: id)
            captureExcludedIDs.removeValue(forKey: id)
        } else if let previousExcluded = captureExcludedIDs[id], previousExcluded != excludedIDs {
            windowCaptures.updateFilter(window: id, filter: filter)
        }
        captureDisplayIDs[id] = display.displayID
        captureExcludedIDs[id] = excludedIDs

        let useVideo = request.allowVideo && VideoToolboxCodec.isAvailable
        let size = WindowCaptureSize(filter: filter, fallbackFrame: display.frame, sourceRect: nil,
                                     opaque: true, useVideo: useVideo, stripOpaqueCorners: false,
                                     includeChildWindows: true, desktop: true)
        let codec = self.videoCodec
        let frame = await windowCaptures.frame(window: id, size: size, refresh: request.refresh,
                                               bitratePercent: request.bitratePercent, makeSource: {
            ScreenCaptureFrameSource(filter: filter, window: id, videoCodec: useVideo ? codec : nil,
                                     frameReady: self.frameReady)
        }, screenshot: {
            do {
                let screenshotSize = WindowCaptureSize(width: size.width, height: size.height,
                                                       sourceRect: nil, opaque: true, useVideo: false,
                                                       stripOpaqueCorners: false, includeChildWindows: true)
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: screenshotSize.configuration()
                )
                let data = await Task.detached { Self.encode(image, stripOpaqueCorners: false) }.value
                if data == nil { self.reportScreenshotFailure(window: id, reason: .rgba_conversion) }
                return data
            } catch {
                self.reportScreenshotFailure(window: id, reason: .failed, code: (error as NSError).code)
                return nil
            }
        })
        guard !stopped, screenRecordingAllowed(),
              desktopSession?.windowID == id, canLaunchDesktop(for: ds.peer) else { return Data() }
        switch frame {
        case .frame(let data): return data
        case .unchanged: return request.legacy ? Data() : Data([0])
        case .unavailable, .failed: return Data()
        }
    }

    private func reportScreenshotFailure(window: UInt64, reason: StageDiagnostics.Detail, code: Int? = nil) {
        let now = ContinuousClock.now
        guard screenshotFailureAt[window].map({ $0.duration(to: now) >= .seconds(2) }) ?? true else { return }
        screenshotFailureAt[window] = now
        StageDiagnostics.record(.host, .screenshotError, reason, window: window, code: code)
    }

    private nonisolated static func encode(_ image: CGImage, stripOpaqueCorners: Bool = false) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= WindowCaptureSize.maxWidth, height <= WindowCaptureSize.maxHeight,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let ptr = pixels.assumingMemoryBound(to: UInt8.self)
        if stripOpaqueCorners {
            WindowCaptureSize.stripCornerMatte(from: ptr, width: width, height: height)
        }
        var header = [UInt32(width).bigEndian, UInt32(height).bigEndian].withUnsafeBytes { Data($0) }
        header.append(ptr, count: width * height * 4)
        return header
    }

    private func resizeWindow(_ body: Data) -> Data {
        struct Request: Decodable {
            let window: UInt64
            let width: UInt32
            let height: UInt32
            let peer: String
        }
        struct Bounds: Encodable {
            let x: Int
            let y: Int
            let width: Int
            let height: Int
        }
        let unavailable = Data("null".utf8)
        if let rawRequest = try? JSONDecoder().decode(Request.self, from: body),
           let ds = desktopSession, rawRequest.window == ds.windowID {
            guard !HostLocalInput.isActive(), screenRecordingAllowed(),
                  ds.peer == rawRequest.peer, canLaunchDesktop(for: rawRequest.peer) else {
                return unavailable
            }
            if ds.target == .virtual && ds.dynamicResolution {
                let scale = clientDisplayMetrics?.scale ?? 2
                activeDesktopVirtualDisplay.setPreferredMode(width: rawRequest.width, height: rawRequest.height,
                                                             scale: scale)
                if let bounds = activeDesktopVirtualBounds {
                    return (try? JSONEncoder().encode(Bounds(x: Int(bounds.minX), y: Int(bounds.minY),
                                                             width: Int(bounds.width), height: Int(bounds.height)))) ?? unavailable
                }
            }
            if let resolved = resolveDesktopDisplay(for: ds, in: audioDisplays) {
                let rect = resolved.display.frame
                return (try? JSONEncoder().encode(Bounds(x: Int(rect.minX), y: Int(rect.minY),
                                                         width: Int(rect.width), height: Int(rect.height)))) ?? unavailable
            }
            return unavailable
        }
        guard let request = try? JSONDecoder().decode(Request.self, from: body),
              !HostLocalInput.isActive(), AXIsProcessTrusted(), screenRecordingAllowed(),
              let surface = windows[request.window], canLaunch(surface.app.id, for: request.peer),
              let process = NSRunningApplication(processIdentifier: surface.pid), !process.isTerminated,
              let launchDate = process.launchDate, launchDate == processes[surface.pid]?.launchDate,
              let current = CGWindowListCopyWindowInfo(.optionIncludingWindow, surface.window.windowID) as? [[String: Any]],
              current.contains(where: {
                  ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == surface.window.windowID &&
                  ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == surface.pid &&
                  ($0[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
              }),
              let target = accessibilityWindow(surface, in: AXUIElementCreateApplication(surface.pid), exactIDOnly: true),
              (axAttribute(target, "AXFullScreen") as? Bool) != true,
              (axAttribute(target, kAXMinimizedAttribute) as? Bool) != true,
              let frame = accessibilityBounds(target) else { return unavailable }
        let desktopTop = CGDisplayBounds(CGMainDisplayID()).maxY
        let visibleFrames = NSScreen.screens.map { screen in
            let frame = screen.visibleFrame
            return CGRect(x: frame.minX, y: desktopTop - frame.maxY, width: frame.width, height: frame.height)
        }
        let requested = CGSize(width: CGFloat(request.width), height: CGFloat(request.height))
        if var size = Self.clampedResize(requested, origin: frame.origin, visibleFrames: visibleFrames),
           size != frame.size, let value = AXValueCreate(.cgSize, &size), !HostLocalInput.isActive() {
            _ = AXUIElementSetAttributeValue(target, kAXSizeAttribute as CFString, value)
        }
        guard let actual = accessibilityBounds(target) else { return unavailable }
        return (try? JSONEncoder().encode(Bounds(x: Int(actual.minX), y: Int(actual.minY),
                                                 width: Int(actual.width), height: Int(actual.height)))) ?? unavailable
    }

    static func clampedResize(_ requested: CGSize, origin: CGPoint, visibleFrames: [CGRect]) -> CGSize? {
        guard requested.width > 0, requested.height > 0,
              let screen = visibleFrames.first(where: { $0.contains(origin) }) else { return nil }
        let width = floor(screen.maxX - origin.x), height = floor(screen.maxY - origin.y)
        guard width >= 100, height >= 60 else { return nil }
        return CGSize(width: min(width, max(100, requested.width)),
                      height: min(height, max(60, requested.height)))
    }

    private func focusWindow(_ body: Data) -> Data? {
        guard !stopped, buttons == 0, keys.isEmpty, AXIsProcessTrusted(), screenRecordingAllowed(), !HostLocalInput.isActive(),
              let id = try? JSONDecoder().decode(UInt64.self, from: body),
              let surface = windows[id], currentPolicy.shares(surface.app.id),
              surface.app.launchURL != nil,
              let process = NSRunningApplication(processIdentifier: surface.pid),
              let launchDate = process.launchDate,
              launchDate == processes[surface.pid]?.launchDate else { return Data() }
        let app = AXUIElementCreateApplication(surface.pid)
        inputFocusConfirmedAt = 0
        guard let target = accessibilityWindow(surface, in: app) else {
            Self.activateProcess(surface.pid, windowID: surface.window.windowID)
            return Data()
        }
        if !isFocused(target, in: app, pid: surface.pid) {
            // The control stream is synchronous. Issue the raise here and let the
            // actual input verify it, instead of making the first click wait twice.
            raiseSurface(surface, target: target, in: app)
        }
        return Data()
    }

    private func activateInstance(_ body: Data) -> Data? {
        guard !stopped, AXIsProcessTrusted(), !HostLocalInput.isActive(),
              let instance = try? JSONDecoder().decode(UInt64.self, from: body),
              let (pid, entry) = processes.first(where: { $0.value.id == instance }),
              let process = NSRunningApplication(processIdentifier: pid),
              process.launchDate == entry.launchDate else { return nil }
        Self.activateProcess(pid)
        return Data()
    }

    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias SetFrontProcessWithOptionsFn = @convention(c) (UnsafePointer<UInt32>, UInt32, UInt32) -> Int32
    private static let frontProcessFns: (getPSN: GetProcessForPIDFn, setFront: SetFrontProcessWithOptionsFn)? = {
        guard let appSvc = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let s1 = dlsym(appSvc, "GetProcessForPID"),
              let s2 = dlsym(sl, "_SLPSSetFrontProcessWithOptions") else { return nil }
        return (
            unsafeBitCast(s1, to: GetProcessForPIDFn.self),
            unsafeBitCast(s2, to: SetFrontProcessWithOptionsFn.self)
        )
    }()

    private static func activateProcess(_ pid: pid_t, windowID: CGWindowID = 0) {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let fns = frontProcessFns {
            var psn: [UInt32] = [0, 0]
            let gotPSN = psn.withUnsafeMutableBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return fns.getPSN(pid, base) == 0 && (buf[0] != 0 || buf[1] != 0)
            }
            if gotPSN {
                psn.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        // 0x200 == kCPSUserGenerated: forces foreground activation even from background on macOS 14+
                        _ = fns.setFront(base, windowID, 0x200)
                    }
                }
            }
        }
        _ = NSRunningApplication(processIdentifier: pid)?.activate(options: windowID == 0 ? .activateAllWindows : [])
    }

    private func raiseSurface(_ surface: Surface, target: AXUIElement, in app: AXUIElement) {
        Self.activateProcess(surface.pid, windowID: surface.window.windowID)
        // An attached Chromium panel does not mean its parent is frontmost.
        // Raise the parent group without taking focus away from a sheet.
        if hasAttachedChild(surface) {
            if !isFocused(target, in: app, pid: surface.pid) {
                _ = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
            }
            return
        }
        _ = AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        _ = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
        _ = AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, target)
    }

    private func focusSurface(_ surface: Surface, target: AXUIElement, in app: AXUIElement,
                              process: NSRunningApplication, pointerVerified: () -> Bool) async -> Bool {
        var current = target
        var retry = false
        return await Self.raiseAndConfirmFocusAsync(shouldAbort: {
            self.stopped || HostLocalInput.isActive() || process.isTerminated ||
                self.windows[surface.id]?.pid != surface.pid ||
                !self.currentPolicy.shares(surface.app.id)
        }, raise: {
            if retry, let fresh = self.accessibilityWindow(surface, in: app, exactIDOnly: true) {
                current = fresh
            }
            retry = true
            self.raiseSurface(surface, target: current, in: app)
            // Chromium may publish focus asynchronously even when an AX setter fails.
            return true
        }, focused: {
            self.isFocused(current, in: app, pid: surface.pid) || pointerVerified()
        })
    }

    private func captureHostCursorBeforeWarp() {
        cursorRestoreTask?.cancel()
        cursorRestoreTask = nil
        if savedHostCursor == nil, let current = CGEvent(source: nil)?.location {
            let onVirtual = virtualDisplay.bounds?.contains(current) == true
            if !onVirtual { savedHostCursor = current }
        }
    }

    private func scheduleHostCursorRestore() {
        cursorRestoreTask?.cancel()
        guard let target = savedHostCursor else { return }
        cursorRestoreTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(25))
            guard let self, !Task.isCancelled, !self.stopped, self.buttons == 0,
                  !HostLocalInput.isActive() else { return }
            self.savedHostCursor = nil
            HostLocalInput.recordSynthetic(.mouseMoved)
            CGWarpMouseCursorPosition(target)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    private func inject(_ body: Data) async -> Data {
        guard let input = try? JSONDecoder().decode(RemoteInput.self, from: body) else { return Data() }
        return await inject(input, peer: nil)
    }

    private func inject(_ input: RemoteInput, peer: String?) async -> Data {
        if let ds = desktopSession, input.window.value == ds.windowID {
            return await injectDesktop(input, session: ds, peer: peer)
        }
        guard !stopped, let remoteEventSource, AXIsProcessTrusted(), screenRecordingAllowed(),
              let surface = windows[input.window.value], currentPolicy.shares(surface.app.id),
              surface.app.launchURL != nil,
              let process = NSRunningApplication(processIdentifier: surface.pid),
              let launchDate = process.launchDate,
              launchDate == processes[surface.pid]?.launchDate else {
            // An empty reply means success to Rust. Never record a press that
            // was discarded during a window enumeration gap.
            return Data(#""input_target_unavailable""#.utf8)
        }
        let pid = surface.pid
        let app = AXUIElementCreateApplication(pid)
        let localActivity = Data(#""local_input_active""#.utf8)
        HostLocalInput.startMonitoring()
        guard !HostLocalInput.isActive() else { return localActivity }
        func unresolved(_ reason: String) -> Data {
            StageDiagnostics.record(.host, .inputRejected, .init(sanitizing: reason), window: surface.id)
            return Data("\"input_target_unavailable:\(reason)\"".utf8)
        }
        let menuAction = input.event.menuAction
        if menuAction != nil {
            guard let peer, canLaunch(surface.app.id, for: peer) else { return unresolved("menu_recheck") }
        }
        let now = CFAbsoluteTimeGetCurrent()
        let buttonChanged = input.event.pointer.map { $0.buttons != buttons } ?? false
        let hover = input.event.pointer.map { $0.buttons == 0 && $0.clickCount == nil && buttons == 0 } == true
        let isContinuous = (input.event.pointer != nil && !buttonChanged) || input.event.scroll != nil
        let isFloatingChild = surface.window.windowLayer > 0 || surface.parentID != nil
        let cachedMatches = inputTarget?.pid == pid && inputTarget?.windowID == surface.window.windowID
            && inputTarget?.launchDate == launchDate
        var target: AXUIElement?
        var verifiedBounds: CGRect?
        func verifyPointer() -> Bool {
            guard keys.isEmpty, buttons == 0 || cachedMatches,
                  !HostLocalInput.isActive(), !process.isTerminated,
                  let bounds = Self.verifiedPointerBounds(input.event, pid: pid, id: surface.window.windowID,
                      active: process.isActive, windows: CGWindowListCopyWindowInfo(
                          [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
            else { return false }
            verifiedBounds = bounds
            return true
        }
        // A pointer-only press has no AX focus to cache. Keep checking the
        // actual window under the pointer through the matching release.
        if !isFloatingChild, cachedMatches, buttons != 0, inputWindow == nil, input.event.pointer != nil {
            guard verifyPointer() else { return unresolved("held_input") }
        } else if cachedMatches, let cachedWindow = inputWindow, isContinuous,
           now - inputFocusConfirmedAt < 0.15 {
            target = cachedWindow
        } else {
            target = accessibilityWindow(surface, in: app)
        }
        if !isFloatingChild && target == nil && verifiedBounds == nil {
            if !hover && buttons == 0 && keys.isEmpty && Self.canRaiseForInput(input.event, previousButtons: 0) {
                Self.activateProcess(pid, windowID: surface.window.windowID)
                for _ in 0..<3 {
                    if verifyPointer() { break }
                    try? await Task.sleep(for: .milliseconds(15))
                    guard !HostLocalInput.isActive(), !Task.isCancelled else { return localActivity }
                    guard !stopped, !process.isTerminated, windows[surface.id]?.pid == pid, screenRecordingAllowed(),
                          currentPolicy.shares(surface.app.id) else { return unresolved("no_ax_window") }
                    target = accessibilityWindow(surface, in: app)
                    if target != nil { break }
                }
            }
            if target == nil && verifiedBounds == nil && !verifyPointer() {
                return hover ? Data() : unresolved("no_ax_window")
            }
        }
        if isFloatingChild {
            if !process.isActive {
                Self.activateProcess(pid, windowID: surface.window.windowID)
            }
        } else if var resolvedTarget = target {
            // The cached object can already be invalid when a tab is detached.
            // The incoming handle must still identify this exact native window.
            var resolvedID: CGWindowID = 0
            let sameTarget = cachedMatches && (inputWindow.map { sameWindow($0, resolvedTarget) } == true ||
                (Self.getAXWindowID?(resolvedTarget, &resolvedID) == .success &&
                 resolvedID != 0 && resolvedID == surface.window.windowID))
            if !sameTarget && (buttons != 0 || !keys.isEmpty) { return unresolved("held_input") }
            let recentlyFocused = sameTarget && process.isActive && isContinuous
                && (now - inputFocusConfirmedAt) < 0.15
            if !recentlyFocused && !isFocused(resolvedTarget, in: app, pid: pid) {
                if buttons != 0 || !keys.isEmpty {
                    guard sameTarget, verifyPointer() else { return unresolved("held_input") }
                } else if Self.canRaiseForInput(input.event, previousButtons: 0) {
                    guard !HostLocalInput.isActive() else { return localActivity }
                    guard await focusSurface(surface, target: resolvedTarget, in: app, process: process,
                                             pointerVerified: verifyPointer) else {
                        return HostLocalInput.isActive() ? localActivity : unresolved("focus_not_confirmed")
                    }
                    guard !stopped, !process.isTerminated, windows[surface.id]?.pid == pid,
                          currentPolicy.shares(surface.app.id), screenRecordingAllowed() else {
                        return unresolved("focus_not_confirmed")
                    }
                    if verifiedBounds == nil, let fresh = accessibilityWindow(surface, in: app, exactIDOnly: true) {
                        resolvedTarget = fresh
                        target = fresh
                    }
                } else {
                    return hover ? Data() : unresolved("not_focused")
                }
            }
            if verifiedBounds == nil {
                if !sameTarget {
                    releaseInput()
                    inputTarget = (pid, surface.window.windowID, launchDate, surface.window.frame)
                    inputBoundsCachedAt = 0
                }
                inputWindow = resolvedTarget
                if !recentlyFocused { inputFocusConfirmedAt = CFAbsoluteTimeGetCurrent() }
            }
        }
        if let verifiedBounds {
            // This proves only this pointer event. Never extend it to typing,
            // scrolling, menu commands or a later click.
            if !cachedMatches { releaseInput() }
            inputTarget = (pid, surface.window.windowID, launchDate, verifiedBounds)
            inputWindow = nil
            inputBoundsCachedAt = 0
            inputFocusConfirmedAt = 0
        }
        guard !HostLocalInput.isActive() else { return localActivity }
        let flags = RemoteInput.flags(input.modifiers)
        if let text = input.event.textInsert?.text ?? input.event.text {
            guard let peer, canLaunch(surface.app.id, for: peer) else { return unresolved("text_recheck") }
            if let target {
                guard acceptsTextInput(in: app, target: target),
                      isFocused(target, in: app, pid: pid), canLaunch(surface.app.id, for: peer) else { return unresolved("text_recheck") }
            }
            guard !HostLocalInput.isActive() else { return localActivity }
            Self.postText(text, keyCode: input.event.textInsert?.macKeyCode, source: remoteEventSource,
                          pid: pid, useHID: process.isActive)
        } else if let action = menuAction {
            guard let peer, canLaunch(surface.app.id, for: peer),
                  let item = menuTree(in: app).actions[action],
                  axAttribute(item, kAXEnabledAttribute) as? Bool == true,
                  target.map({ isFocused($0, in: app, pid: pid) }) ?? process.isActive,
                  canLaunch(surface.app.id, for: peer) else { return unresolved("menu_recheck") }
            guard !HostLocalInput.isActive() else { return localActivity }
            guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { return unresolved("menu_recheck") }
        } else if let key = input.event.key, let code = RemoteInput.keyCode(for: key.usage),
           !(flags.contains(.maskCommand) && [UInt32(0x2b), 0x14, 0x0b].contains(key.usage)) {
            let event = CGEvent(keyboardEventSource: remoteEventSource, virtualKey: code, keyDown: key.pressed)
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
            if process.isActive {
                HostLocalInput.recordSynthetic(key.pressed ? .keyDown : .keyUp)
                if !flags.isEmpty { HostLocalInput.recordSynthetic(.flagsChanged) }
                event?.post(tap: .cghidEventTap)
            } else {
                event?.postToPid(pid)
            }
            if key.pressed { keys.insert(code) } else { keys.remove(code) }
        } else if let point = input.event.pointer {
            let frame: CGRect
            if let verifiedBounds {
                frame = verifiedBounds
            } else if isContinuous, let cached = inputTarget, cached.windowID == surface.window.windowID,
               (now - inputBoundsCachedAt) < 0.08 {
                frame = cached.bounds
            } else {
                let resolved = target.flatMap(accessibilityBounds)
                    ?? Self.liveWindowBounds(windowID: surface.window.windowID)
                    ?? surface.window.frame
                frame = resolved
                if inputTarget?.windowID == surface.window.windowID {
                    inputTarget?.bounds = resolved
                    inputBoundsCachedAt = now
                }
            }
            pointer = Self.pointerLocation(point, in: frame)
            if buttonChanged {
                HostLocalInput.recordSynthetic(.mouseMoved)
                CGWarpMouseCursorPosition(pointer)
                CGAssociateMouseAndMouseCursorPosition(1)
                lastScrollWarp = pointer
            }
            for (bit, button, down, up) in [
                (UInt32(1), CGMouseButton.left, CGEventType.leftMouseDown, CGEventType.leftMouseUp),
                (UInt32(2), .right, .rightMouseDown, .rightMouseUp)
            ] where (buttons ^ point.buttons) & bit != 0 {
                let mouseType = (point.buttons & bit != 0) ? down : up
                let event = CGEvent(mouseEventSource: remoteEventSource, mouseType: mouseType,
                                    mouseCursorPosition: pointer, mouseButton: button)
                event?.flags = flags
                event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, point.clickCount ?? 1)))
                event?.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(surface.window.windowID))
                event?.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(surface.window.windowID))
                HostLocalInput.recordSynthetic(mouseType)
                if !flags.isEmpty { HostLocalInput.recordSynthetic(.flagsChanged) }
                event?.post(tap: .cghidEventTap)
            }
            if buttons == point.buttons {
                let type: CGEventType = buttons & 1 != 0 ? .leftMouseDragged : buttons & 2 != 0 ? .rightMouseDragged : .mouseMoved
                let event = CGEvent(mouseEventSource: remoteEventSource, mouseType: type, mouseCursorPosition: pointer,
                                    mouseButton: buttons & 2 != 0 ? .right : .left)
                event?.flags = flags
                event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
                event?.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(surface.window.windowID))
                event?.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(surface.window.windowID))
                HostLocalInput.recordSynthetic(type)
                event?.post(tap: .cghidEventTap)
                lastScrollWarp = pointer
            }
            buttons = point.buttons
        } else if let scroll = input.event.scroll {
            let needsWarp = lastScrollWarp.map({ abs($0.x - pointer.x) > 2 || abs($0.y - pointer.y) > 2 }) ?? true
            if needsWarp {
                HostLocalInput.recordSynthetic(.mouseMoved)
                CGWarpMouseCursorPosition(pointer)
                CGAssociateMouseAndMouseCursorPosition(1)
                lastScrollWarp = pointer
            }
            let event = CGEvent(scrollWheelEvent2Source: remoteEventSource, units: .pixel, wheelCount: 2,
                                wheel1: Int32(max(-120, min(120, scroll.dy))),
                                wheel2: Int32(max(-120, min(120, scroll.dx))), wheel3: 0)
            event?.location = pointer
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
            HostLocalInput.recordSynthetic(.scrollWheel)
            if !flags.isEmpty { HostLocalInput.recordSynthetic(.flagsChanged) }
            event?.post(tap: .cghidEventTap)
        }
        return Data()
    }

    static func canRaiseForInput(_ event: RemoteInput.Event, previousButtons: UInt32) -> Bool {
        event.menuAction != nil || event.pointer?.beginsPress(previous: previousButtons) == true
    }

    static func raiseAndConfirmFocus(raise: () -> Bool, focused: () -> Bool) -> Bool {
        raise() && focused()
    }

    static func raiseAndConfirmFocusAsync(
        attempts: Int = 12,
        delay: Duration = .milliseconds(15),
        shouldAbort: () -> Bool = { false },
        raise: () -> Bool,
        focused: () -> Bool
    ) async -> Bool {
        guard !shouldAbort(), raise() else { return false }
        if focused() { return true }
        let total = max(1, attempts)
        for attempt in 1..<total {
            try? await Task.sleep(for: delay)
            if Task.isCancelled || shouldAbort() { return false }
            if focused() { return true }
            if attempt == total / 2 {
                _ = raise()
                if focused() { return true }
            }
        }
        return false
    }

    private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> OSStatus
    private static let coreDockNotify: CoreDockSendNotificationFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let sym = dlsym(handle, "CoreDockSendNotification") else { return nil }
        return unsafeBitCast(sym, to: CoreDockSendNotificationFn.self)
    }()

    private func triggerHostSystemAction(_ action: String) {
        switch action {
        case "mission_control":
            if let notify = Self.coreDockNotify {
                _ = notify("com.apple.expose.awake" as CFString, nil)
            } else {
                let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
                Task { _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
            }
        case "app_windows":
            if let notify = Self.coreDockNotify {
                _ = notify("com.apple.expose.front.awake" as CFString, nil)
            }
        case "show_desktop":
            if let notify = Self.coreDockNotify {
                _ = notify("com.apple.showdesktop.awake" as CFString, nil)
            }
        case "launchpad":
            for path in ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"]
            where FileManager.default.fileExists(atPath: path) {
                let url = URL(fileURLWithPath: path)
                Task { _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
                return
            }
            if let notify = Self.coreDockNotify {
                _ = notify("com.apple.launchpad.toggle" as CFString, nil)
            }
        default:
            break
        }
    }

    private func injectDesktop(_ input: RemoteInput, session ds: DesktopSession, peer: String?) async -> Data {
        guard !stopped, let remoteEventSource, AXIsProcessTrusted(), screenRecordingAllowed(),
              connectedPeers.contains(ds.peer), canLaunchDesktop(for: ds.peer) else {
            return Data(#""input_target_unavailable""#.utf8)
        }
        if let peer, (peer != ds.peer || !canLaunchDesktop(for: peer)) {
            return Data(#""input_target_unavailable""#.utf8)
        }
        HostLocalInput.startMonitoring()
        guard !HostLocalInput.isActive() else {
            return Data(#""local_input_active""#.utf8)
        }

        if let action = input.event.menuAction {
            if action == "sra.desktop.display:virtual" {
                let vBounds = await ensureDesktopVirtualDisplay()
                if vBounds != nil, desktopSession?.windowID == ds.windowID {
                    desktopSession?.target = .virtual
                    desktopDisplayFilter = nil
                    lastDesktopDisplayScan = nil
                    windowCaptures.stop(window: ds.windowID)
                    captureDisplayIDs.removeValue(forKey: ds.windowID)
                    syncDesktopBackdrop()
                    _ = gatherPhysicalWindowsToVirtualDisplay(exitFullScreen: false)
                    frameReady()
                }
                return Data()
            } else if action.hasPrefix("sra.desktop.display:"),
                      let rawID = UInt32(action.dropFirst("sra.desktop.display:".count)) {
                if desktopSession?.windowID == ds.windowID {
                    desktopSession?.target = .physical(rawID)
                    desktopDisplayFilter = nil
                    lastDesktopDisplayScan = nil
                    windowCaptures.stop(window: ds.windowID)
                    captureDisplayIDs.removeValue(forKey: ds.windowID)
                    syncDesktopBackdrop()
                    frameReady()
                }
                return Data()
            } else if action == "sra.desktop.dynamic_resolution" {
                if desktopSession?.windowID == ds.windowID {
                    desktopSession?.dynamicResolution.toggle()
                }
                return Data()
            } else if action == "sra.desktop.action:gather_windows" {
                if desktopSession?.target == .virtual {
                    _ = gatherPhysicalWindowsToVirtualDisplay(exitFullScreen: true)
                }
                return Data()
            } else if action.hasPrefix("sra.desktop.rel:") {
                let parts = action.dropFirst("sra.desktop.rel:".count).split(separator: ",")
                if parts.count == 2, let dx = Int64(parts[0]), let dy = Int64(parts[1]),
                   let resolved = resolveDesktopDisplay(for: ds, in: audioDisplays) {
                    let frame = resolved.display.frame
                    desktopInputActive = true
                    let base = lastDesktopPointer ?? CGPoint(x: frame.midX, y: frame.midY)
                    let next = CGPoint(
                        x: max(frame.minX, min(frame.maxX - 1, base.x + CGFloat(dx))),
                        y: max(frame.minY, min(frame.maxY - 1, base.y + CGFloat(dy)))
                    )
                    pointer = next
                    lastDesktopPointer = next
                    HostLocalInput.recordSynthetic(.mouseMoved)
                    CGWarpMouseCursorPosition(pointer)
                    CGAssociateMouseAndMouseCursorPosition(1)
                    let type: CGEventType = buttons & 1 != 0 ? .leftMouseDragged : buttons & 2 != 0 ? .rightMouseDragged : .mouseMoved
                    let event = CGEvent(mouseEventSource: remoteEventSource, mouseType: type, mouseCursorPosition: pointer,
                                        mouseButton: buttons & 2 != 0 ? .right : .left)
                    event?.flags = RemoteInput.flags(input.modifiers)
                    event?.setIntegerValueField(.mouseEventDeltaX, value: dx)
                    event?.setIntegerValueField(.mouseEventDeltaY, value: dy)
                    event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
                    HostLocalInput.recordSynthetic(type)
                    event?.post(tap: .cghidEventTap)
                    lastScrollWarp = pointer
                }
                return Data()
            } else if action.hasPrefix("sra.desktop.action:") {
                let name = String(action.dropFirst("sra.desktop.action:".count))
                triggerHostSystemAction(name)
                return Data()
            }
            return Data()
        }

        guard let resolved = resolveDesktopDisplay(for: ds, in: audioDisplays) else {
            return Data(#""input_target_unavailable""#.utf8)
        }
        let frame = resolved.display.frame
        let flags = RemoteInput.flags(input.modifiers)

        if let text = input.event.textInsert?.text ?? input.event.text {
            Self.postText(text, keyCode: input.event.textInsert?.macKeyCode, source: remoteEventSource,
                          pid: 0, useHID: true)
        } else if let key = input.event.key, let code = RemoteInput.keyCode(for: key.usage) {
            desktopInputActive = true
            let event = CGEvent(keyboardEventSource: remoteEventSource, virtualKey: code, keyDown: key.pressed)
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
            HostLocalInput.recordSynthetic(key.pressed ? .keyDown : .keyUp)
            if !flags.isEmpty { HostLocalInput.recordSynthetic(.flagsChanged) }
            event?.post(tap: .cghidEventTap)
            if key.pressed { keys.insert(code) } else { keys.remove(code) }
        } else if let point = input.event.pointer {
            desktopInputActive = true
            let previousPointer = lastDesktopPointer ?? pointer
            pointer = Self.pointerLocation(point, in: frame)
            let dx = Int64((pointer.x - previousPointer.x).rounded())
            let dy = Int64((pointer.y - previousPointer.y).rounded())
            lastDesktopPointer = pointer
            // Always update the real WindowServer cursor position on Remote Desktop so Dock magnification,
            // browser/Electron hover states, menus, and system cursor shapes track smoothly at 60-120 Hz.
            HostLocalInput.recordSynthetic(.mouseMoved)
            CGWarpMouseCursorPosition(pointer)
            CGAssociateMouseAndMouseCursorPosition(1)
            lastScrollWarp = pointer
            for (bit, button, down, up) in [
                (UInt32(1), CGMouseButton.left, CGEventType.leftMouseDown, CGEventType.leftMouseUp),
                (UInt32(2), .right, .rightMouseDown, .rightMouseUp),
            ] where (buttons ^ point.buttons) & bit != 0 {
                let mouseType = (point.buttons & bit != 0) ? down : up
                let event = CGEvent(mouseEventSource: remoteEventSource, mouseType: mouseType,
                                    mouseCursorPosition: pointer, mouseButton: button)
                event?.flags = flags
                event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, point.clickCount ?? 1)))
                HostLocalInput.recordSynthetic(mouseType)
                if !flags.isEmpty { HostLocalInput.recordSynthetic(.flagsChanged) }
                event?.post(tap: .cghidEventTap)
            }
            if buttons == point.buttons {
                let type: CGEventType = buttons & 1 != 0 ? .leftMouseDragged : buttons & 2 != 0 ? .rightMouseDragged : .mouseMoved
                let event = CGEvent(mouseEventSource: remoteEventSource, mouseType: type, mouseCursorPosition: pointer,
                                    mouseButton: buttons & 2 != 0 ? .right : .left)
                event?.flags = flags
                event?.setIntegerValueField(.mouseEventDeltaX, value: dx)
                event?.setIntegerValueField(.mouseEventDeltaY, value: dy)
                event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
                HostLocalInput.recordSynthetic(type)
                event?.post(tap: .cghidEventTap)
            }
            buttons = point.buttons
        } else if let scroll = input.event.scroll {
            let needsWarp = lastScrollWarp.map({ abs($0.x - pointer.x) > 2 || abs($0.y - pointer.y) > 2 }) ?? true
            if needsWarp {
                HostLocalInput.recordSynthetic(.mouseMoved)
                CGWarpMouseCursorPosition(pointer)
                CGAssociateMouseAndMouseCursorPosition(1)
                lastScrollWarp = pointer
            }
            let event = CGEvent(scrollWheelEvent2Source: remoteEventSource, units: .pixel, wheelCount: 2,
                                wheel1: Int32(max(-120, min(120, scroll.dy))),
                                wheel2: Int32(max(-120, min(120, scroll.dx))), wheel3: 0)
            event?.location = pointer
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
            HostLocalInput.recordSynthetic(.scrollWheel)
            if !flags.isEmpty { HostLocalInput.recordSynthetic(.flagsChanged) }
            event?.post(tap: .cghidEventTap)
        }
        return Data()
    }

    private static let standardCursorHashes: [(String, Data)] = {
        let pairs: [(String, NSCursor)] = [
            ("iBeam", .iBeam),
            ("pointingHand", .pointingHand),
            ("openHand", .openHand),
            ("closedHand", .closedHand),
            ("crosshair", .crosshair),
            ("resizeLeftRight", .resizeLeftRight),
            ("resizeUpDown", .resizeUpDown),
            ("arrow", .arrow),
        ]
        return pairs.compactMap { name, cursor in
            guard let tiff = cursor.image.tiffRepresentation else { return nil }
            return (name, tiff)
        }
    }()

    private func currentSystemCursorKind() -> String {
        guard let current = NSCursor.currentSystem,
              let tiff = current.image.tiffRepresentation else {
            return "arrow"
        }
        for (name, ref) in Self.standardCursorHashes where ref == tiff {
            return name
        }
        return "arrow"
    }

    private func desktopWindowContext(_ ds: DesktopSession, peer: String) -> Data? {
        guard AXIsProcessTrusted(), screenRecordingAllowed(),
              ds.peer == peer, canLaunchDesktop(for: peer) else {
            return Data("null".utf8)
        }
        let resolved = resolveDesktopDisplay(for: ds, in: audioDisplays)
        let isVirtual = resolved?.isVirtual == true
        let physical = physicalDisplays(in: audioDisplays)

        var displayChildren: [RemoteWindowContext.Item] = [
            .init(id: "sra.desktop.display:virtual",
                  title: String(localized: "Remote Desktop Virtual Display"),
                  enabled: true,
                  checked: isVirtual,
                  shortcut: "",
                  modifiers: 0,
                  children: []),
        ]
        for (idx, disp) in physical.enumerated() {
            let checked = !isVirtual && resolved?.display.displayID == disp.displayID
            let label = Self.physicalDisplayTitle(index: idx + 1, isMain: disp.displayID == CGMainDisplayID(),
                                                  total: physical.count)
            displayChildren.append(.init(id: "sra.desktop.display:\(disp.displayID)",
                                         title: label,
                                         enabled: true,
                                         checked: checked,
                                         shortcut: "",
                                         modifiers: 0,
                                         children: []))
        }

        let viewChildren: [RemoteWindowContext.Item] = [
            .init(id: "sra.desktop.dynamic_resolution",
                  title: String(localized: "Dynamic Resolution"),
                  enabled: isVirtual,
                  checked: isVirtual && ds.dynamicResolution,
                  shortcut: "",
                  modifiers: 0,
                  children: []),
            .init(id: "sra.desktop.cursor:\(currentSystemCursorKind())",
                  title: "cursor",
                  enabled: false,
                  checked: false,
                  shortcut: "",
                  modifiers: 0,
                  children: []),
        ]

        let actionChildren: [RemoteWindowContext.Item] = [
            .init(id: "sra.desktop.action:gather_windows",
                  title: String(localized: "Gather Main Display Windows"),
                  enabled: isVirtual,
                  checked: false,
                  shortcut: "",
                  modifiers: 0,
                  children: []),
            .init(id: "sra.desktop.action:launchpad",
                  title: String(localized: "Apps"),
                  enabled: true,
                  checked: false,
                  shortcut: "",
                  modifiers: 0,
                  children: []),
            .init(id: "sra.desktop.action:mission_control",
                  title: String(localized: "Mission Control"),
                  enabled: true,
                  checked: false,
                  shortcut: "",
                  modifiers: 0,
                  children: []),
            .init(id: "sra.desktop.action:app_windows",
                  title: String(localized: "App Windows"),
                  enabled: true,
                  checked: false,
                  shortcut: "",
                  modifiers: 0,
                  children: []),
            .init(id: "sra.desktop.action:show_desktop",
                  title: String(localized: "Desktop"),
                  enabled: true,
                  checked: false,
                  shortcut: "",
                  modifiers: 0,
                  children: []),
        ]

        let menus: [RemoteWindowContext.Item] = [
            .init(id: "sra.desktop.menu.displays", title: String(localized: "Displays"), enabled: true,
                  checked: false, shortcut: "", modifiers: 0, children: displayChildren),
            .init(id: "sra.desktop.menu.view", title: String(localized: "View"), enabled: true,
                  checked: false, shortcut: "", modifiers: 0, children: viewChildren),
            .init(id: "sra.desktop.menu.actions", title: String(localized: "Actions"), enabled: true,
                  checked: false, shortcut: "", modifiers: 0, children: actionChildren),
        ]
        return try? JSONEncoder().encode(
            RemoteWindowContext(window: WireID(value: ds.windowID), menus: menus, caret: nil, editableText: true)
        )
    }

    private func windowContext(_ body: Data) -> Data? {
        struct Request: Decodable { let window: UInt64; let peer: String }
        if let rawReq = try? JSONDecoder().decode(Request.self, from: body),
           let ds = desktopSession, rawReq.window == ds.windowID {
            return desktopWindowContext(ds, peer: rawReq.peer)
        }
        guard let request = try? JSONDecoder().decode(Request.self, from: body),
              AXIsProcessTrusted(), screenRecordingAllowed(),
              let surface = windows[request.window], canLaunch(surface.app.id, for: request.peer),
              let launchDate = processes[surface.pid]?.launchDate,
              NSRunningApplication(processIdentifier: surface.pid)?.launchDate == launchDate else {
            return Data("null".utf8)
        }
        let app = AXUIElementCreateApplication(surface.pid)
        let menus = currentMenus(for: surface, launch: launchDate, peer: request.peer)
        let target = accessibilityWindow(surface, in: app)
        let focused = target.map { isFocused($0, in: app, pid: surface.pid) } ?? false
        let liveFrame = target.flatMap(accessibilityBounds)
            ?? Self.liveWindowBounds(windowID: surface.window.windowID)
            ?? surface.window.frame
        let selection = focused ? target.flatMap { editableSelection(in: app, target: $0) } : nil
        let editable = focused && (selection != nil || target.map { acceptsTextInput(in: app, target: $0) } == true)
        let caret = selection.flatMap { self.caret(element: $0.element, selection: $0.range, frame: liveFrame) }
            ?? (editable ? self.focusedElementCaret(in: app, target: target, frame: liveFrame) : nil)
        guard canLaunch(surface.app.id, for: request.peer) else { return Data("null".utf8) }
        return try? JSONEncoder().encode(RemoteWindowContext(window: WireID(value: request.window), menus: menus,
                                                            caret: caret, editableText: editable))
    }

    // AX menu traversal can make hundreds of synchronous calls to another
    // app. Never hold up the session/input loop for a periodic menu poll.
    // Actions still re-read the live menu and verify focus before performing it.
    private func currentMenus(for surface: Surface, launch: Date, peer: String) -> [RemoteWindowContext.Item] {
        let id = surface.id, pid = surface.pid
        let snapshot = menuSnapshot.flatMap { entry in
            entry.window == id && entry.pid == pid && entry.launch == launch ? entry : nil
        }
        if menuScan == nil, buttons == 0,
           snapshot.map({ $0.time.duration(to: .now) >= .milliseconds(800) }) ?? true {
            menuScan = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                let items = await Task.detached(priority: .utility) {
                    self.menuTree(in: AXUIElementCreateApplication(pid)).items
                }.value
                guard !Task.isCancelled else { return }
                self.menuScan = nil
                guard self.windows[id]?.pid == pid, self.processes[pid]?.launchDate == launch,
                      self.connectedPeers.contains(peer), self.screenRecordingAllowed(),
                      self.canLaunch(surface.app.id, for: peer) else { return }
                self.menuSnapshot = (id, pid, launch, .now, items)
            }
        }
        return snapshot?.items ?? []
    }

    nonisolated private func axAttribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    nonisolated private func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    nonisolated private func menuTree(in app: AXUIElement) -> (items: [RemoteWindowContext.Item], actions: [String: AXUIElement]) {
        guard let bar = axElement(axAttribute(app, kAXMenuBarAttribute)) else { return ([], [:]) }
        var budget = 240
        var titleBudget = 8_192
        var actions: [String: AXUIElement] = [:]
        func read(_ parent: AXUIElement, path: String, depth: Int) -> [RemoteWindowContext.Item] {
            guard depth < 8, budget > 0,
                  let children = axAttribute(parent, kAXChildrenAttribute) as? [AXUIElement] else { return [] }
            var items: [RemoteWindowContext.Item] = []
            for (index, child) in children.enumerated() {
                guard budget > 0 else { break }
                budget -= 1
                let role = axAttribute(child, kAXRoleAttribute) as? String
                if role == kAXMenuRole {
                    items += read(child, path: "\(path)/\(index)", depth: depth + 1)
                    continue
                }
                guard role == kAXMenuBarItemRole || role == kAXMenuItemRole,
                      let title = axAttribute(child, kAXTitleAttribute) as? String,
                      !title.isEmpty, title.utf8.count <= min(512, titleBudget),
                      !(depth == 0 && index == 0 && (title == "Apple" || title == "")) else { continue }
                let identifier = (axAttribute(child, kAXIdentifierAttribute) as? String).flatMap {
                    $0.utf8.count <= 512 ? $0 : nil
                } ?? ""
                let itemPath = "\(path)/\(index):\(identifier.utf8.count):\(identifier):\(title.utf8.count):\(title)"
                titleBudget -= title.utf8.count
                let id = SHA256.hash(data: Data(itemPath.utf8)).map { String(format: "%02x", $0) }.joined()
                let modifiers = (axAttribute(child, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.uint32Value ?? 0
                let shortcut = axAttribute(child, kAXMenuItemCmdCharAttribute) as? String ?? ""
                let subtree = read(child, path: itemPath, depth: depth + 1)
                let enabled = axAttribute(child, kAXEnabledAttribute) as? Bool ?? false
                if enabled && subtree.isEmpty && role == kAXMenuItemRole,
                   (axAttribute(child, kAXChildrenAttribute) as? [AXUIElement])?.isEmpty != false {
                    actions[id] = child
                }
                items.append(.init(id: id, title: title, enabled: enabled,
                                   checked: (axAttribute(child, kAXMenuItemMarkCharAttribute) as? String)?.isEmpty == false,
                                   shortcut: shortcut.count == 1 ? shortcut.lowercased() : "",
                                   modifiers: (modifiers & 8 == 0 ? 8 : 0) | (modifiers & 1) | (modifiers & 2 == 0 ? 0 : 4) |
                                       (modifiers & 4 == 0 ? 0 : 2),
                                   children: subtree))
            }
            return items
        }
        let items = read(bar, path: "", depth: 0)
        return (items, actions)
    }

    private func acceptsTextInput(in app: AXUIElement, target: AXUIElement) -> Bool {
        if editableSelection(in: app, target: target) != nil { return true }
        guard let element = axElement(axAttribute(app, kAXFocusedUIElementAttribute)) else {
            // Electron / Chromium / Terminal windows often do not expose an AX child element when focused;
            // allow local IME while the target window itself is focused.
            return true
        }
        if let window = axElement(axAttribute(element, kAXWindowAttribute)), !sameWindow(window, target) {
            return false
        }
        let role = axAttribute(element, kAXRoleAttribute) as? String ?? ""
        let nonTextRoles: Set<String> = [
            kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
            kAXMenuItemRole, kAXMenuRole, kAXSliderRole, kAXToolbarRole, kAXTabGroupRole
        ]
        return !nonTextRoles.contains(role)
    }

    private func focusedElementCaret(in app: AXUIElement, target: AXUIElement?, frame: CGRect) -> RemoteWindowContext.Caret? {
        guard frame.width > 0, frame.height > 0,
              let element = axElement(axAttribute(app, kAXFocusedUIElementAttribute)) else { return nil }
        if let target, let window = axElement(axAttribute(element, kAXWindowAttribute)), !sameWindow(window, target) {
            return nil
        }
        guard let bounds = accessibilityBounds(element),
              bounds.width > 0, bounds.height > 0, bounds.height <= frame.height * 0.6,
              frame.insetBy(dx: -4, dy: -4).contains(bounds.origin) else { return nil }
        let anchorHeight = min(bounds.height, 24)
        let anchorY = bounds.minY + (bounds.height - anchorHeight) / 2
        return .init(
            x: max(0, min(1, (bounds.minX + 8 - frame.minX) / frame.width)),
            y: max(0, min(1, (anchorY - frame.minY) / frame.height)),
            width: 1 / frame.width,
            height: anchorHeight / frame.height
        )
    }

    private func editableSelection(in app: AXUIElement, target: AXUIElement) -> (element: AXUIElement, range: CFRange)? {
        guard let element = axElement(axAttribute(app, kAXFocusedUIElementAttribute)),
              let window = axElement(axAttribute(element, kAXWindowAttribute)), sameWindow(window, target),
              let range = axAttribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(range) == AXValueGetTypeID() else { return nil }
        var selection = CFRange()
        guard AXValueGetValue(unsafeDowncast(range, to: AXValue.self), .cfRange, &selection),
              selection.location >= 0,
              [kAXSelectedTextAttribute, kAXValueAttribute].contains(where: { attribute in
                  var writable = DarwinBoolean(false)
                  return AXUIElementIsAttributeSettable(element, attribute as CFString, &writable) == .success && writable.boolValue
              }) else { return nil }
        return (element, selection)
    }

    private func caret(element: AXUIElement, selection: CFRange, frame: CGRect) -> RemoteWindowContext.Caret? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        var selection = selection
        selection.length = 0
        guard let caretRange = AXValueCreate(.cfRange, &selection) else { return nil }
        var value: CFTypeRef?
        var rect = CGRect.zero
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                          caretRange, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgRect, &rect),
              !rect.isEmpty || rect.height > 0,
              [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite),
              frame.insetBy(dx: -2, dy: -2).contains(rect.origin) else { return nil }
        return .init(x: (rect.minX - frame.minX) / frame.width, y: (rect.minY - frame.minY) / frame.height,
                     width: rect.width / frame.width, height: rect.height / frame.height)
    }

    static func unicodeEvents(_ units: [UInt16], keyCode: UInt16?, source: CGEventSource) -> [CGEvent] {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode ?? 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode ?? 0, keyDown: false) else { return [] }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
        up.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
        units.withUnsafeBufferPointer { down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
        return [down, up]
    }

    private static func postText(_ text: String, keyCode: UInt16?, source: CGEventSource, pid: pid_t, useHID: Bool = false) {
        func post(_ units: [UInt16]) {
            let events = unicodeEvents(units, keyCode: keyCode, source: source)
            if useHID {
                HostLocalInput.recordSynthetic(.keyDown)
                HostLocalInput.recordSynthetic(.keyUp)
                events.forEach { $0.post(tap: .cghidEventTap) }
            } else {
                events.forEach { $0.postToPid(pid) }
            }
        }
        var units: [UInt16] = []
        for scalar in text.unicodeScalars {
            let next = String(scalar).utf16
            if units.count + next.count > 20 { post(units); units.removeAll(keepingCapacity: true) }
            units.append(contentsOf: next)
        }
        if !units.isEmpty { post(units) }
    }

    private func releaseInput() {
        let wasDesktopInput = desktopInputActive
        defer {
            keys.removeAll()
            buttons = 0
            desktopInputActive = false
            inputTarget = nil
            inputWindow = nil
            inputFocusConfirmedAt = 0
            inputBoundsCachedAt = 0
            lastScrollWarp = nil
        }
        if wasDesktopInput && inputTarget == nil, let remoteEventSource, AXIsProcessTrusted() {
            for key in keys {
                let event = CGEvent(keyboardEventSource: remoteEventSource, virtualKey: key, keyDown: false)
                event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
                HostLocalInput.recordSynthetic(.keyUp)
                event?.post(tap: .cghidEventTap)
            }
            for (bit, button, up) in [
                (UInt32(1), CGMouseButton.left, CGEventType.leftMouseUp),
                (UInt32(2), .right, .rightMouseUp),
            ] where buttons & bit != 0 {
                let event = CGEvent(mouseEventSource: remoteEventSource, mouseType: up,
                                    mouseCursorPosition: pointer, mouseButton: button)
                event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
                HostLocalInput.recordSynthetic(up)
                event?.post(tap: .cghidEventTap)
            }
            return
        }
        guard let target = inputTarget, let remoteEventSource, AXIsProcessTrusted(),
              NSRunningApplication(processIdentifier: target.pid)?.launchDate == target.launchDate else { return }
        for key in keys {
            let event = CGEvent(keyboardEventSource: remoteEventSource, virtualKey: key, keyDown: false)
            event?.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
            event?.postToPid(target.pid)
        }
        let bounds = inputWindow.flatMap(accessibilityBounds).map(target.bounds.union) ?? target.bounds
        Self.mouseCancellationEvents(source: remoteEventSource, buttons: buttons, bounds: bounds,
                                     windowID: target.windowID).forEach { $0.postToPid(target.pid) }
    }

    static func mouseCancellationEvents(source: CGEventSource, buttons: UInt32,
                                        bounds: CGRect, windowID: CGWindowID) -> [CGEvent] {
        let outside = CGPoint(x: bounds.minX - 32, y: bounds.minY - 32)
        let held: [(UInt32, CGMouseButton, CGEventType, CGEventType)] = [
            (1, .left, .leftMouseDragged, .leftMouseUp),
            (2, .right, .rightMouseDragged, .rightMouseUp),
        ]
        return held.filter { buttons & $0.0 != 0 }.flatMap { _, button, drag, up in
            [drag, up].compactMap { type in
                guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                          mouseCursorPosition: outside, mouseButton: button) else { return nil }
                event.setIntegerValueField(.eventSourceUserData, value: HostLocalInput.syntheticTag)
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowID))
                event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(windowID))
                return event
            }
        }
    }

    private func hasAttachedChild(_ surface: Surface) -> Bool {
        !(compositedChildIDs[surface.id]?.isEmpty ?? true) ||
            windows.values.contains { $0.parentID == surface.id && $0.instance == surface.instance }
    }

    static func matchesWindowIdentity(pid: pid_t, id: CGWindowID, otherPID: pid_t, otherID: CGWindowID) -> Bool {
        pid > 0 && pid == otherPID && id != 0 && id == otherID
    }

    private static func pointerLocation(_ point: RemoteInput.Pointer, in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + max(0, min(0.999, point.x)) * frame.width,
                y: frame.minY + max(0, min(0.999, point.y)) * frame.height)
    }

    // Use one front-to-back snapshot for both the current geometry and hit
    // test. A window may have moved to another display since the last scan.
    static func verifiedPointerBounds(_ event: RemoteInput.Event, pid: pid_t, id: CGWindowID, active: Bool,
                                      windows: @autoclosure () -> [[String: Any]]?) -> CGRect? {
        guard active, let point = event.pointer, event.key == nil, event.scroll == nil,
              !event.requiresWindowContext, let list = windows(),
              let target = list.first(where: {
                  ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id &&
                  ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
              }),
              let raw = target[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: raw), !bounds.isEmpty,
              hitMatches(pid: pid, id: id, at: pointerLocation(point, in: bounds), windows: list) else { return nil }
        return bounds
    }

    static func hitMatches(pid: pid_t, id: CGWindowID, at point: CGPoint, windows: [[String: Any]]) -> Bool {
        for info in windows {
            if (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue == 0 { continue }
            guard let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: raw), frame.contains(point) else { continue }
            guard let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { return false }
            return matchesWindowIdentity(pid: pid, id: id, otherPID: owner, otherID: number)
        }
        return false
    }

    private func sameWindow(_ lhs: AXUIElement, _ rhs: AXUIElement) -> Bool {
        if CFEqual(lhs, rhs) { return true }
        // Tabs may replace AX objects without replacing the native window.
        var pid: pid_t = 0, otherPID: pid_t = 0
        var id: CGWindowID = 0, otherID: CGWindowID = 0
        guard AXUIElementGetPid(lhs, &pid) == .success,
              AXUIElementGetPid(rhs, &otherPID) == .success,
              Self.getAXWindowID?(lhs, &id) == .success,
              Self.getAXWindowID?(rhs, &otherID) == .success else { return false }
        return Self.matchesWindowIdentity(pid: pid, id: id, otherPID: otherPID, otherID: otherID)
    }

    private func isFocused(_ target: AXUIElement, in app: AXUIElement, pid: pid_t) -> Bool {
        guard NSRunningApplication(processIdentifier: pid)?.isActive == true else { return false }
        if let focused = axElement(axAttribute(app, kAXFocusedWindowAttribute)) {
            if sameWindow(focused, target) { return true }
            // A floating panel is only evidence for its own parent.
            var childID: CGWindowID = 0, parentID: CGWindowID = 0
            guard Self.getAXWindowID?(focused, &childID) == .success, childID != 0,
                  Self.getAXWindowID?(target, &parentID) == .success, parentID != 0,
                  let surface = windows.values.first(where: { $0.pid == pid && $0.window.windowID == parentID }) else { return false }
            return compositedChildIDs[surface.id]?.contains(childID) == true ||
                windows.values.contains { $0.parentID == surface.id && $0.window.windowID == childID }
        }
        guard let main = axElement(axAttribute(app, kAXMainWindowAttribute)) else { return false }
        return sameWindow(main, target)
    }

    private static func liveWindowBounds(windowID: CGWindowID) -> CGRect? {
        guard windowID != 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let dict = list.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: dict)
    }

    private func accessibilityWindow(_ surface: Surface, in app: AXUIElement, exactIDOnly: Bool = false) -> AXUIElement? {
        var candidates: [AXUIElement] = []
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
           let list = value as? [AXUIElement] {
            for window in list {
                var id: CGWindowID = 0
                if Self.getAXWindowID?(window, &id) == .success, id == surface.window.windowID {
                    return window
                }
            }
            candidates.append(contentsOf: list)
        }
        // Include sheets attached to windows (e.g. Mac Catalyst / SwiftUI welcome & modal sheets)
        for win in Array(candidates) {
            var sheetsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, "AXSheets" as CFString, &sheetsRef) == .success,
               let sheets = sheetsRef as? [AXUIElement] {
                for sheet in sheets where !candidates.contains(where: { CFEqual($0, sheet) }) {
                    candidates.append(sheet)
                }
            }
        }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                var roleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success,
                   let role = roleRef as? String,
                   role == (kAXWindowRole as String) || role == (kAXSheetRole as String),
                   !candidates.contains(where: { CFEqual($0, child) }) {
                    candidates.append(child)
                }
            }
        }
        for attr in [kAXFocusedWindowAttribute as CFString, kAXMainWindowAttribute as CFString] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, attr, &ref) == .success,
               let raw = ref, CFGetTypeID(raw) == AXUIElementGetTypeID() {
                let el = unsafeDowncast(raw, to: AXUIElement.self)
                if !candidates.contains(where: { CFEqual($0, el) }) { candidates.append(el) }
            }
        }
        guard !candidates.isEmpty else { return nil }
        let ids = candidates.map { window -> CGWindowID? in
            var id: CGWindowID = 0
            guard Self.getAXWindowID?(window, &id) == .success, id != 0 else { return nil }
            return id
        }
        if let exact = ids.firstIndex(of: surface.window.windowID) { return candidates[exact] }
        if exactIDOnly { return nil }
        let matches = candidates.indices.filter { ids[$0] == nil }.map { index in
            let window = candidates[index]
            var title: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
            return (window, title as? String, accessibilityBounds(window))
        }
        guard let index = Self.fallbackAXWindowIndex(title: surface.window.title, frame: surface.window.frame,
                                                    candidates: matches.map { ($0.1, $0.2) }) else { return nil }
        return matches[index].0
    }

    private typealias AXWindowIDLookup = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getAXWindowID: AXWindowIDLookup? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: AXWindowIDLookup.self)
    }()

    static func fallbackAXWindowIndex(title: String?, frame: CGRect, candidates: [(title: String?, bounds: CGRect?)]) -> Int? {
        let matches = candidates.indices.filter { index in
            guard let bounds = candidates[index].bounds else { return false }
            return abs(bounds.minX - frame.minX) < 3 && abs(bounds.minY - frame.minY) < 3 &&
                abs(bounds.width - frame.width) < 3 && abs(bounds.height - frame.height) < 3
        }
        let titled = matches.filter { index in
            guard let title, !title.isEmpty else { return false }
            return candidates[index].title == title
        }
        return titled.count == 1 ? titled.first : nil
    }

    private func accessibilityBounds(_ window: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size, CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(size, to: AXValue.self), .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    private nonisolated static func iconData(_ icon: NSImage) -> Data? {
        for dimension in [96, 64, 40] {
            var rect = NSRect(x: 0, y: 0, width: dimension, height: dimension)
            guard let image = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
                  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: dimension, pixelsHigh: dimension,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
            context.cgContext.interpolationQuality = .high
            context.cgContext.draw(image, in: rect)
            if let data = bitmap.representation(using: .png, properties: [:]),
               data.count <= 16384 || dimension == 40 {
                return data
            }
        }
        return nil
    }
}
