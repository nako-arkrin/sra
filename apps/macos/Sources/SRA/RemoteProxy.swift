#if DEBUG || SRA_EXPERIMENTAL_TRIAL
import AppKit
import CryptoKit

struct ProxyMessage: Codable {
    enum Kind: String, Codable {
        case open, close, wallpaper, frame, videoFrame, resync, launching, stopLaunching, quitApp, syncClipboard, input, minimize, restore, resize, context, requestContext, inputPaused, dropFiles
        case videoQuality, frameFlow, interrupted, retryConnection, frameFailed, retryFrame, latency, latencyVisibility, updateSurface, reconnecting, focus, requestResize
    }
    let kind: Kind
    let id: UInt64
    var surface: RemoteSurface?
    var input: RemoteInput?
    var fileDrop: RemoteFileDrop?
    var width: Int?
    var height: Int?
    var codec: UInt8?
    var keyframe: Bool?
    var payloadLength: Int?
    var receivedNs: UInt64?
    var deadlineNs: UInt64?
    var localIME: Bool?
    var paused: Bool?
    var context: RemoteWindowContext?
    var requestID: String?
    var latency: StageLatency?
    var showLatencyOverlay: Bool?
    var syncSize: Bool?
    var resizeRequestID: UInt64?
    var wallpaper: Data?
    var hostName: String?
    var hostModel: String?
    var appName: String?
    var animateEntry: Bool?
    var flow: FrameFlow?
    var quality: VideoQualityReport?
}

final class ProxyChannel: @unchecked Sendable {
    private let input: FileHandle
    private let output: FileHandle
    private let reader = DispatchQueue(label: "sra.proxy.read", qos: .userInitiated)
    private let writer = DispatchQueue(label: "sra.proxy.write", qos: .userInitiated)
    private let frames = RemoteFrameInbox()

    init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
    }

    static func pair() throws -> (FileHandle, FileHandle) {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let local = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        var enabled: Int32 = 1
        for fd in sockets {
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        return (local, child)
    }

    func start(receive: @escaping @MainActor (ProxyMessage, Data) -> Void, ended: @escaping @MainActor () -> Void) {
        startReader(prepareVideo: false, receive: { message, data, _, _ in receive(message, data) }, ended: ended)
    }

    // The most recent waiting frame still needs to be presented. Earlier
    // frames are decoded for references but need not occupy another refresh.
    static func shouldCatchUp(queuedUs: UInt32, hasNewer: Bool) -> Bool {
        hasNewer && queuedUs >= 16_667
    }

    private let incomingVideo = VideoBacklog(limit: 3)

    func startReader(prepareVideo: Bool, receive: @escaping @MainActor
                     (ProxyMessage, Data, VideoToolboxCodec.DisplayPacket?, Bool) -> Void,
                     ended: @escaping @MainActor () -> Void) {
        reader.async {
            while let (message, data) = try? self.read() {
                guard prepareVideo, message.kind == .videoFrame, let codec = message.codec else {
                    if message.kind == .close || message.kind == .reconnecting {
                        self.incomingVideo.reset(message.id)
                    }
                    DispatchQueue.main.async { receive(message, data, nil, false) }
                    continue
                }
                let id = message.id
                let refresh: () -> Void = { [weak channel = self] in
                    channel?.send(.init(kind: .resync, id: id))
                }
                guard let ticket = self.incomingVideo.reserve(window: id, keyframe: message.keyframe == true,
                                                              resync: refresh) else { continue }
                guard let packet = VideoToolboxCodec.DisplayPacket(data, codec: codec) else {
                    refresh()
                    continue
                }
                DispatchQueue.main.async {
                    guard ticket.valid else { return }
                    receive(message, Data(), packet, ticket.hasNewer)
                }
            }
            DispatchQueue.main.async { ended() }
        }
    }

    func send(_ message: ProxyMessage) {
        writer.async { try? self.write(message, data: Data()) }
    }

    func display(_ frame: RemoteFrameInbox.Frame, id: UInt64) {
        guard frames.append(window: id, frame: frame) else { return }
        writer.async {
            for (id, frame) in self.frames.drain() {
                try? self.write(.init(kind: .frame, id: id, width: frame.width, height: frame.height), data: frame.bytes)
            }
        }
    }

    func displayVideo(_ data: Data, ticket: VideoBacklog.Ticket, id: UInt64, width: Int, height: Int, codec: UInt8, keyframe: Bool, receivedNs: UInt64, deadlineNs: UInt64) {
        writer.async {
            guard ticket.valid else { return }
            defer { withExtendedLifetime(ticket) {} }
            try? self.write(.init(kind: .videoFrame, id: id, width: width, height: height,
                                  codec: codec, keyframe: keyframe, payloadLength: data.count, receivedNs: receivedNs, deadlineNs: deadlineNs), data: data)
        }
    }

    func disconnect() {
        shutdown(input.fileDescriptor, SHUT_RDWR)
    }

    private func write(_ message: ProxyMessage, data: Data) throws {
        let metadata = try JSONEncoder().encode(message)
        try output.write(contentsOf: [UInt32(metadata.count).bigEndian].withUnsafeBytes { Data($0) })
        try output.write(contentsOf: metadata)
        if !data.isEmpty { try output.write(contentsOf: data) }
    }

    private func readExactly(_ count: Int) throws -> Data? {
        var data = Data()
        while data.count < count {
            guard let block = try input.read(upToCount: count - data.count), !block.isEmpty else { return nil }
            if data.isEmpty { data = block } else { data.append(block) }
        }
        return data
    }

    private func read() throws -> (ProxyMessage, Data)? {
        guard let header = try readExactly(4) else { return nil }
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...65536).contains(count), let metadata = try readExactly(count) else { return nil }
        let message = try JSONDecoder().decode(ProxyMessage.self, from: metadata)
        if message.kind == .videoFrame {
            guard let len = message.payloadLength, (1...(4096 * 2160 * 4)).contains(len),
                  let payload = try readExactly(len) else { return nil }
            return (message, payload)
        }
        guard message.kind == .frame else { return (message, Data()) }
        guard let w = message.width, let h = message.height, (1...4096).contains(w), (1...2160).contains(h),
              let frame = try readExactly(w * h * 4) else { return nil }
        return (message, frame)
    }
}

@MainActor
final class RemoteProxy {
    let process: Process
    let channel: ProxyChannel
    private let bundleID: String

    init(app: RemoteApp, receive: @escaping @MainActor (ProxyMessage) -> Void, ended: @escaping @MainActor () -> Void) throws {
        guard let source = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        let identity = SHA256.hash(data: Data("\(app.device.id)\u{0}\(app.id)".utf8)).map { String(format: "%02x", $0) }.joined()
        bundleID = "io.github.nako-arkrin.sra.proxy.\(identity)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SRA-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let disallowed = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let name = String(String.UnicodeScalarView(app.name.unicodeScalars.filter { !disallowed.contains($0) }.prefix(55)))
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let bundle = root.appendingPathComponent("\(name.isEmpty ? "Remote App" : name).app")
        let contents = bundle.appendingPathComponent("Contents")
        let binaries = contents.appendingPathComponent("MacOS")
        let binary = binaries.appendingPathComponent("SRAProxy")
        do {
            try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: binary)
            var info: [String: Any] = [
                "CFBundleIdentifier": bundleID,
                "CFBundleName": app.name,
                "CFBundleDisplayName": app.name,
                "CFBundleExecutable": "SRAProxy",
                "CFBundlePackageType": "APPL",
                "CFBundleVersion": "1"
            ]
            let resources = contents.appendingPathComponent("Resources")
            if let strings = Bundle.main.url(forResource: "Localizable", withExtension: "strings",
                                             subdirectory: nil, localization: "zh-Hans") {
                let localization = resources.appendingPathComponent("zh-Hans.lproj")
                try FileManager.default.createDirectory(at: localization, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: strings, to: localization.appendingPathComponent("Localizable.strings"))
            }
            if !app.fileExtensions.isEmpty || !app.contentTypes.isEmpty {
                var docType: [String: Any] = [
                    "CFBundleTypeName": "\(app.name) Document",
                    "CFBundleTypeRole": "Editor",
                    "LSHandlerRank": "Alternate",
                ]
                if !app.fileExtensions.isEmpty {
                    docType["CFBundleTypeExtensions"] = app.fileExtensions
                }
                if !app.contentTypes.isEmpty {
                    docType["LSItemContentTypes"] = app.contentTypes
                }
                info["CFBundleDocumentTypes"] = [docType]
            }
            if let icon = app.icon, let image = NSImage(data: icon),
               let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
               let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                image.draw(in: NSRect(x: 0, y: 0, width: 128, height: 128))
                NSGraphicsContext.restoreGraphicsState()
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
                    var icns = Data("icns".utf8)
                    icns.append(contentsOf: [UInt32(png.count + 16).bigEndian].withUnsafeBytes { Data($0) })
                    icns.append(contentsOf: "ic07".utf8)
                    icns.append(contentsOf: [UInt32(png.count + 8).bigEndian].withUnsafeBytes { Data($0) })
                    icns.append(png)
                    try icns.write(to: resources.appendingPathComponent("Remote.icns"))
                    info["CFBundleIconFile"] = "Remote.icns"
                }
            }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            let signer = Process()
            signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signer.arguments = ["--force", "--sign", "-", bundle.path]
            signer.standardError = FileHandle.nullDevice
            try signer.run()
            signer.waitUntilExit()
            guard signer.terminationStatus == 0 else { throw CocoaError(.executableLoad) }

            let (local, child) = try ProxyChannel.pair()
            channel = ProxyChannel(input: local, output: local)
            process = Process()
            process.executableURL = binary
            process.arguments = ["--sra-proxy-helper"]
            process.standardInput = child
            process.standardOutput = child
            let channel = self.channel
            process.terminationHandler = { _ in
                channel.disconnect()
                try? FileManager.default.removeItem(at: root)
            }
            try process.run()
            try? child.close()
            channel.start(receive: { message, _ in receive(message) }, ended: ended)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func stop() { channel.disconnect() }

    func focus(window: UInt64) {
        yieldActivation()
        channel.send(.init(kind: .focus, id: window))
    }

    func yieldActivation() {
        if let application = NSRunningApplication(processIdentifier: process.processIdentifier) {
            NSApp.yieldActivation(to: application)
        } else {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
    }
}

@MainActor
private final class RemoteProxyAppDelegate: NSObject, NSApplicationDelegate {
    let channel: ProxyChannel
    var onActivate: (() -> Void)?
    var allowTerminate = false

    init(channel: ProxyChannel) {
        self.channel = channel
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if allowTerminate { return .terminateNow }
        // Route user-initiated Quit (Cmd+Q, App Menu -> Quit, Dock icon -> Quit) to the Host instead of
        // silently killing the local proxy and leaving the remote app running on the Host.
        channel.send(.init(kind: .quitApp, id: 0))
        return .terminateCancel
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        onActivate?()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        onActivate?()
        if !flag {
            NSRunningApplication.current.activate(options: .activateAllWindows)
            sender.activate()
        }
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let paths = RemoteFileDrop.regularFilePaths(from: urls)
        guard !paths.isEmpty else { return }
        let drop = RemoteFileDrop(window: WireID(value: 0), paths: paths, x: 0.5, y: 0.5)
        channel.send(.init(kind: .dropFiles, id: 0, fileDrop: drop))
    }
}

@MainActor
enum RemoteProxyHelper {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let appItem = NSMenuItem()
        appItem.title = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "SRA"
        let submenu = NSMenu()
        let quit = submenu.addItem(withTitle: String(localized: "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = app
        appItem.submenu = submenu
        let channel = ProxyChannel(input: .standardInput, output: .standardOutput)
        var windows: [UInt64: RemoteWindow] = [:]
        func presentPopovers(for id: UInt64) {
            guard let window = windows[id] else { return }
            if let parentID = window.surface.parent?.value, let parent = windows[parentID] {
                window.presentChildIfReady(on: parent)
            }
            // A menu belonging to a sheet can arrive before both ancestors.
            var pending = [window]
            while let parent = pending.popLast() {
                for child in windows.values where child.surface.parent?.value == parent.surface.id {
                    if child.presentChildIfReady(on: parent) { pending.append(child) }
                }
            }
        }
        let menu = RemoteMenuBar(applicationItem: appItem) { input in
            guard windows[input.window.value]?.acceptsRemoteInteraction == true else { return }
            channel.send(.init(kind: .input, id: input.window.value, input: input))
        }
        app.mainMenu = menu.menu
        let delegate = RemoteProxyAppDelegate(channel: channel)
        app.delegate = delegate
        var contexts: [UInt64: RemoteWindowContext] = [:]
        var keyID: UInt64?
        var launchAttentionID: Int?
        var launchBounceTimer: Timer?
        func stopLaunchBounce() {
            launchBounceTimer?.invalidate()
            launchBounceTimer = nil
            if let request = launchAttentionID {
                app.cancelUserAttentionRequest(request)
                launchAttentionID = nil
            }
        }
        delegate.onActivate = { stopLaunchBounce() }
        let refresh = Timer(timeInterval: 0.4, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard app.isActive, let id = keyID, windows[id]?.allowsContextPoll == true else { return }
                channel.send(.init(kind: .requestContext, id: id))
            }
        }
        RunLoop.main.add(refresh, forMode: .default)
        channel.startReader(prepareVideo: true) { message, data, packet, hasNewer in
            switch message.kind {
            case .launching:
                guard windows.isEmpty else { return }
                stopLaunchBounce()
                launchAttentionID = app.requestUserAttention(.criticalRequest)
                launchBounceTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { _ in
                    MainActor.assumeIsolated { stopLaunchBounce() }
                }
            case .stopLaunching:
                stopLaunchBounce()
            case .open:
                stopLaunchBounce()
                guard let surface = message.surface, surface.id == message.id, windows[surface.id] == nil else { return }
                let window = RemoteWindow(surface: surface, wallpaper: message.wallpaper,
                                          hostName: message.hostName ?? "", hostModel: message.hostModel,
                                          appName: message.appName ?? "", animateEntry: message.animateEntry == true, deliver: { input in
                    channel.send(.init(kind: .input, id: surface.id, input: input))
                }, onDropFiles: { drop in
                    channel.send(.init(kind: .dropFiles, id: surface.id, fileDrop: drop))
                }, localIME: message.localIME == true, requestResize: message.syncSize == true ? { bounds, requestID in
                    channel.send(.init(kind: .requestResize, id: surface.id, width: bounds.width, height: bounds.height,
                                       resizeRequestID: requestID))
                } : nil)
                window.reportFlow = { flow in
                    channel.send(.init(kind: .frameFlow, id: surface.id, flow: flow))
                }
                window.setInputPaused(message.paused == true)
                window.updateLatency(message.latency)
                window.setLatencyOverlayVisible(message.showLatencyOverlay == true)
                window.didClose = {
                    windows.removeValue(forKey: surface.id)
                    contexts.removeValue(forKey: surface.id)
                    if keyID == surface.id {
                        keyID = nil
                        menu.update(window: nil, items: [])
                    }
                    channel.send(.init(kind: .close, id: surface.id))
                }
                window.requestClose = {
                    channel.send(.init(kind: .close, id: surface.id))
                }
                window.didSetMinimized = { minimized in
                    if !minimized { presentPopovers(for: surface.id) }
                    if minimized, keyID == surface.id {
                        keyID = nil
                        menu.update(window: nil, items: [])
                    }
                    channel.send(.init(kind: minimized ? .minimize : .restore, id: surface.id))
                }
                window.requestTextContext = { request in
                    channel.send(.init(kind: .requestContext, id: surface.id, requestID: request))
                }
                window.requestResync = {
                    channel.send(.init(kind: .resync, id: surface.id))
                }
                window.onBeforePaste = {
                    channel.send(.init(kind: .syncClipboard, id: surface.id))
                }
                window.didBecomeKey = {
                    keyID = surface.id
                    menu.update(window: surface.id, items: contexts[surface.id]?.menus ?? [])
                    channel.send(.init(kind: .focus, id: surface.id))
                }
                windows[surface.id] = window
                window.firstFrameReady = { presentPopovers(for: surface.id) }
                // A popup may arrive before its parent. Neither attaching nor
                // ordering it is safe until both have actual content.
                if surface.parent == nil {
                    window.showWindow(nil)
                    window.window?.makeKeyAndOrderFront(nil)
                    NSRunningApplication.current.activate(options: .activateAllWindows)
                    app.activate()
                }
            case .close:
                let window = windows.removeValue(forKey: message.id)
                for child in windows.values where child.surface.parent?.value == message.id {
                    child.hideChild()
                }
                contexts.removeValue(forKey: message.id)
                if keyID == message.id {
                    keyID = nil
                    menu.update(window: nil, items: [])
                }
                if let child = window?.window {
                    let parent = child.parent
                    parent?.removeChildWindow(child)
                    if keyID == message.id || keyID == nil {
                        parent?.makeKeyAndOrderFront(nil)
                    }
                }
                window?.didClose = nil
                window?.close()
            case .frame:
                guard let w = message.width, let h = message.height else { return }
                windows[message.id]?.display(data, width: w, height: h)
            case .videoFrame:
                guard let w = message.width, let h = message.height, let window = windows[message.id],
                      let codec = message.codec, let packet else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                let arrival = min(now, message.receivedNs ?? now)
                let deadline = message.deadlineNs ?? arrival
                let lateUs = UInt32(clamping: (now - min(now, deadline)) / 1_000)
                let behind = ProxyChannel.shouldCatchUp(queuedUs: lateUs, hasNewer: hasNewer)
                let busy = window.videoRendererBusy
                window.displayVideo(packet, width: w, height: h, codec: codec, keyframe: message.keyframe == true,
                                    decodeOnly: behind, deadlineNs: deadline) { [weak window] submitted in
                    guard let window else { return }
                    let finished = DispatchTime.now().uptimeNanoseconds
                    window.videoQueueUs = UInt32(clamping: (finished - arrival) / 1_000)
                    if let quality = window.qualityMeter.sample(arrival: arrival, now: finished, deadline: deadline,
                                                               presented: submitted, rendererBusy: busy) {
                        channel.send(.init(kind: .videoQuality, id: message.id, quality: quality))
                    }
                    if let report = window.videoMeter.sample(arrival: arrival, now: finished, submitted: submitted,
                                                            latency: window.stageLatency, rendererUs: (finished - now) / 1_000) {
                        window.reportVideoFlow(report)
                    }
                }
            case .focus:
                if message.id == 0 {
                    stopLaunchBounce()
                    NSRunningApplication.current.activate(options: .activateAllWindows)
                    app.activate()
                    return
                }
                guard let target = windows[message.id],
                      let window = windows[target.surface.parent?.value ?? message.id]?.window else { return }
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
                NSRunningApplication.current.activate(options: .activateAllWindows)
                app.activate()
            case .resize:
                guard let w = message.width, let h = message.height, let window = windows[message.id] else { return }
                // Validate the request ID before changing either size or surface.
                window.resize(message.surface?.bounds ?? .init(width: w, height: h),
                              requestID: message.resizeRequestID, updatedSurface: message.surface, localIME: message.localIME)
                if let parentID = window.surface.parent?.value, let parentWindow = windows[parentID] {
                    window.positionRelative(to: parentWindow)
                } else {
                    for child in windows.values where child.surface.parent?.value == message.id {
                        child.positionRelative(to: window)
                    }
                }
            case .context:
                guard let window = windows[message.id], let context = message.context,
                      context.window.value == message.id else { return }
                contexts[message.id] = context
                window.updateContext(context)
                if keyID == message.id { menu.update(window: message.id, items: context.menus) }
            case .inputPaused:
                windows[message.id]?.setInputPaused(message.paused == true)
            case .wallpaper:
                if let data = message.wallpaper { windows[message.id]?.updateWallpaper(data) }
            case .updateSurface:
                guard let window = windows[message.id], let surface = message.surface, surface.id == message.id else { return }
                window.updateSurface(surface, localIME: message.localIME == true)
                if let parentID = surface.parent?.value, let parentWindow = windows[parentID] {
                    window.positionRelative(to: parentWindow)
                } else {
                    for child in windows.values where child.surface.parent?.value == message.id {
                        child.positionRelative(to: window)
                    }
                }
            case .frameFailed:
                windows[message.id]?.showFrameFailure {
                    channel.send(.init(kind: .retryFrame, id: message.id))
                }
            case .interrupted:
                contexts.removeValue(forKey: message.id)
                if keyID == message.id { menu.update(window: message.id, items: []) }
                guard let window = windows[message.id] else { return }
                window.requestClose = nil
                window.showInterruption {
                    channel.send(.init(kind: .retryConnection, id: message.id))
                }
            case .reconnecting:
                let reconnecting = message.paused == true
                if reconnecting {
                    contexts.removeValue(forKey: message.id)
                    if keyID == message.id { menu.update(window: message.id, items: []) }
                }
                windows[message.id]?.setReconnecting(reconnecting)
                if !reconnecting { presentPopovers(for: message.id) }
            case .latency:
                if let window = windows[message.id] {
                    var sample = message.latency
                    if sample?.decodeUs == nil { sample?.clientQueueUs = window.videoQueueUs }
                    window.updateLatency(sample)
                }
            case .latencyVisibility:
                windows[message.id]?.setLatencyOverlayVisible(message.showLatencyOverlay == true)
            default: break
            }
        } ended: {
            delegate.allowTerminate = true
            app.terminate(nil)
        }
        app.run()
    }
}
#endif
