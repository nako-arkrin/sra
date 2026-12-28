import AppKit
import CSRA
import Foundation
import OSLog
import Network

struct PairingPrompt: Identifiable {
    static let lifetime: Duration = .seconds(30)

    enum ID: Hashable { case host(UInt64), client }

    let id: ID
    let peer: String
    let device: String
    let code: String
    let deadline: ContinuousClock.Instant

    var hostToken: UInt64? {
        if case .host(let token) = id { return token }
        return nil
    }

    var host: Bool { hostToken != nil }

    func secondsRemaining(at now: ContinuousClock.Instant = .now) -> Int {
        guard now < deadline else { return 0 }
        let remaining = now.duration(to: deadline).components
        return Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0)
    }
}

private final class PlatformResponse: @unchecked Sendable {
    let completed = DispatchSemaphore(value: 0)
    var bytes: Data?
}

struct AutomaticHostSelection {
    var enabled = true
    var manualHosts: Set<String>
    private var retryAfter: [String: ContinuousClock.Instant] = [:]

    init(manualHosts: Set<String>) { self.manualHosts = manualHosts }

    mutating func forget(_ peer: String) {
        manualHosts.insert(peer)
        retryAfter.removeValue(forKey: peer)
    }

    mutating func triedTailscale(_ peer: String, now: ContinuousClock.Instant = .now) {
        retryAfter[peer] = now.advanced(by: .seconds(15))
    }

    func nextHost(in devices: [RemoteDevice], trusted: Set<String>, remembered: [RemoteDevice] = [],
                  preferred: String? = nil, now: ContinuousClock.Instant = .now) -> RemoteDevice? {
        guard enabled else { return nil }
        func eligible(_ device: RemoteDevice) -> Bool {
            trusted.contains(device.id) && !manualHosts.contains(device.id)
                && (retryAfter[device.id].map { $0 <= now } ?? true)
        }
        let nearby = devices.filter(eligible)
        let away = remembered.filter(eligible)
        return nearby.first { $0.id == preferred } ?? away.first { $0.id == preferred }
            ?? nearby.first ?? away.min { first, second in
                switch (retryAfter[first.id], retryAfter[second.id]) {
                case let (first?, second?): first < second
                case (nil, _?): true
                default: false
                }
            }
    }

    func allowsCatalog(for peer: String, disconnectedHost: String?) -> Bool {
        !manualHosts.contains(peer) && (enabled || peer != disconnectedHost)
    }
}

/// The last session ID reported by each trusted Host, resumed on the next automatic connection.
struct ResumableSessions: Equatable {
    private(set) var sessions: [String: String]

    init(_ stored: [String: String] = [:]) {
        sessions = stored.filter { Self.valid($0.value) }
    }

    func session(for host: String) -> String? { sessions[host] }

    mutating func record(_ session: String?, for host: String) {
        guard let session, Self.valid(session) else { return }
        sessions[host] = session
    }

    mutating func forget(_ host: String) { sessions.removeValue(forKey: host) }

    private static func valid(_ session: String) -> Bool {
        session.utf8.count == 64 && session.allSatisfy(\.isHexDigit)
    }
}

struct ReconnectWindowSnapshot {
    private(set) var missing: Set<UInt64>

    mutating func retain(_ surface: RemoteSurface, matching previous: RemoteSurface?) -> Bool {
        guard missing.contains(surface.id), let previous,
              previous.app?.value == surface.app?.value,
              previous.instance?.value == surface.instance?.value else { return false }
        missing.remove(surface.id)
        return true
    }

    mutating func remove(_ id: UInt64) { missing.remove(id) }
}

private final class EventContext {
    weak var session: CoreSession?
    let generation: UUID
    let trust: CoreTrust
    private let frameLock = NSLock()
    private var frameInbox = RemoteFrameInbox()
    let audio = RemoteAudioPlayer()
    let hostAudio = HostAudioReader()
    let mediaClock = MediaClock()
    let outgoingVideo = VideoBacklog()
    let desktopVideoQueue = DispatchQueue(label: "SRA.DesktopVideoPrepare", qos: .userInteractive)
    private var desktops = Set<UInt64>()
    func isDesktop(_ id: UInt64) -> Bool { frameLock.withLock { desktops.contains(id) } }
    func setDesktop(_ id: UInt64, active: Bool) {
        frameLock.withLock {
            if active { desktops.insert(id) } else { desktops.remove(id) }
        }
    }
    func clearDesktops() { frameLock.withLock { desktops.removeAll() } }
    let videoCodec = VideoToolboxCodec()

    init(_ session: CoreSession, generation: UUID, trust: CoreTrust) {
        self.session = session
        self.generation = generation
        self.trust = trust
    }

    var frames: RemoteFrameInbox { frameLock.withLock { frameInbox } }

    func separateFrames() {
        frameLock.withLock { frameInbox = RemoteFrameInbox() }
    }
}

@MainActor
final class CoreSession: ObservableObject {
    static let experimentalRemoteWindows: Bool = {
        #if SRA_EXPERIMENTAL_TRIAL
        true
        #elseif DEBUG
        ProcessInfo.processInfo.environment["SRA_EXPERIMENTAL_REMOTE_WINDOWS"] == "1"
        #else
        false
        #endif
    }()

    @Published private(set) var devices: [RemoteDevice] = []
    @Published private(set) var hosting = false
    private let hostTeardownQueue = DispatchQueue(label: "io.github.nako-arkrin.sra.host-teardown", qos: .utility)
    private var pendingHostTeardowns = 0
    var isHostStopping: Bool { pendingHostTeardowns > 0 }
    let sharedDrive = SharedDriveMount()
    @Published private(set) var sharedFolders: [String: [SharedFolder]] = [:]

    func setSharedFolders(_ folders: [SharedFolder], for peer: String) -> Bool {
        guard let handle, hosting, pairedClients.contains(where: { $0.id == peer }),
              let data = try? JSONEncoder().encode(folders) else { return false }
        let ok = sra_set_shared_folders(handle, peer, String(decoding: data, as: UTF8.self)) == 0
        sharedFolders[peer] = ok && !folders.isEmpty ? folders : nil
        return ok
    }

    @Published private(set) var hostPeers: [RemoteDevice] = []
    @Published private(set) var paired: [RemoteDevice] = []
    @Published private(set) var pairedClients: [RemoteDevice] = []
    var pairedDevices: [RemoteDevice] {
        let hosts = Set(paired.map(\.id))
        return (paired + pairedClients.filter { !hosts.contains($0.id) })
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    @Published private(set) var prompt: PairingPrompt?
    @Published private(set) var connected: String? {
        didSet {
            wallpaperRetry?.cancel()
            wallpaperRetry = nil
            wallpaperRetries = 0
        }
    }
    @Published private(set) var connectionRoute: ConnectionRoute?
    @Published private(set) var stageLatency: StageLatency?
    @Published var showLatencyOverlay = false {
        didSet {
            guard showLatencyOverlay != oldValue else { return }
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            for (id, app) in remoteWindows {
                if let desktop = desktopWindows[id] {
                    desktop.setLatencyOverlayVisible(showLatencyOverlay)
                } else {
                    proxies[app]?.proxy.channel.send(.init(kind: .latencyVisibility, id: id,
                                                           showLatencyOverlay: showLatencyOverlay))
                }
            }
            #endif
        }
    }
    @Published private(set) var reconnecting = false
    @Published private(set) var deviceID: String?
    @Published private(set) var hostPort: UInt16?
    @Published private(set) var relay: RelayConfiguration?
    @Published private(set) var disconnecting = false
    @Published private(set) var library = RemoteAppLibrary()
    @Published private(set) var catalogRequests: [String: RemoteDevice] = [:]
    @Published private(set) var remoteInputPaused = false
    @Published var error: String?

    private let profile: String
    private let name: String
    private let defaults: UserDefaults
    private let localTailscaleIPv4: () -> String?
    private let presenceClient = TailscalePresenceClient()
    private var presenceSharing = TailscalePresenceSharing()
    private var presenceRefresh: Task<Void, Never>?
    private var refreshingPeer: String?
    private var presenceHosts: [String: TailscaleDiscoveredHost] = [:]
    private var lanDevices: [String: RemoteDevice] = [:]
    private var summaryLatencyThrottle = LatencyThrottle()
    weak var model: AppModel?
    private var hostBackend: MacHostBackend?
    private var mediaContext: EventContext? {
        context.map { Unmanaged<EventContext>.fromOpaque($0).takeUnretainedValue() }
    }
    @Published var shareAppAudio: Bool {
        didSet {
            defaults.set(shareAppAudio, forKey: "shareAppAudio")
            if let handle { sra_set_host_audio_allowed(handle, shareAppAudio) }
            if !shareAppAudio { hostBackend?.stopAudio() }
        }
    }
    @Published var useVirtualDisplay: Bool {
        didSet {
            defaults.set(useVirtualDisplay, forKey: "useVirtualDisplay")
            hostBackend?.setVirtualDisplayEnabled(useVirtualDisplay)
        }
    }
    @Published var playAppAudio: Bool {
        didSet {
            defaults.set(playAppAudio, forKey: "playAppAudio")
            mediaContext?.audio.setEnabled(playAppAudio && connected != nil && !disconnecting)
            if connected != nil { sendRemoteCommand(["command": "audio", "enabled": playAppAudio]) }
        }
    }
    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
    private var pendingWindows: [UInt64: (surface: RemoteSurface, frame: RemoteFrameInbox.Frame?, latency: StageLatency?)] = [:]
    private var launchWatch = LaunchStageWatch()
    @Published private var dockInstances = DockAppInstances()
    @Published private var dockBackgroundApps: Set<String> = []
    private var appClosePromptActive = false
    @Published private var windowSurfaces: [UInt64: RemoteSurface] = [:]
    private var detachedWindows = DetachedProxyWindows()
    private var remoteWindows: [UInt64: String] = [:]
    private var windowLatencyThrottles: [UInt64: LatencyThrottle] = [:]
    private var activeProxyWindows: Set<UInt64> = []
    private var reconnectSnapshot: ReconnectWindowSnapshot?
    private var reconnectMinimized: Set<UInt64> = []
    private var remoteWindowContext = false
    private var remoteWindowResize = false
    private var resizeRequests: [UInt64: UInt64] = [:]
    private var proxies: [String: (token: UUID, proxy: RemoteProxy)] = [:]
    private var desktopWindows: [UInt64: RemoteWindow] = [:]
    private var desktopCursorPollTask: Task<Void, Never>?
    private var desktopPointerMoved = false
    private final class HostHandleBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handle: OpaquePointer?
        func set(_ handle: OpaquePointer?) { lock.withLock { self.handle = handle } }
        func notifyFrameReady() {
            lock.withLock {
                if let handle { sra_notify_frame_ready(handle) }
            }
        }
        func notifyAudioReady() {
            lock.withLock {
                if let handle { sra_notify_audio_ready(handle) }
            }
        }
    }
    private let hostHandleBox = HostHandleBox()
    private struct InterruptedApp {
        let peer: String
        let appID: String
        let proxy: RemoteProxy
        var windows: Set<UInt64>
    }
    private var interruptedApps: [UUID: InterruptedApp] = [:]
    private var retryApp: (peer: String, appID: String)?
    private var firstWindowTransition = FirstWindowTransition()
    private var launchingProxyApps: Set<String> = []
    private var pendingQuitApps: [UInt64: String] = [:]
    #endif
    private var handle: OpaquePointer?
    private var context: UnsafeMutableRawPointer?
    private var generation = UUID()
    private var trust: CoreTrust?
    private var hostModels: [String: String] = [:] {
        didSet {
            if oldValue != hostModels { defaults.set(hostModels, forKey: "pairedHostModels") }
        }
    }
    private var wallpapers: [String: Data] = [:]
    private var wallpaperRetry: Task<Void, Never>?
    private var wallpaperRetries = 0
    private var publishedTrustSnapshot: Data?
    private var addresses: [String: String] = [:]
    @Published private(set) var preferredHostPort: UInt16?
    @Published private(set) var autoRouterPortMapping: Bool
    @Published private(set) var routerPortMappingState: RouterPortMappingState = .idle
    private var routerPortMapper: RouterPortMapper?
    @Published private(set) var cloudflareSignaling: CloudflareSignalingConfiguration?
    @Published private(set) var hostSignalingState: CloudflareSignalingState = .off
    @Published private(set) var holePunchPeerEndpoint: String?
    private var hostSignalingDaemon: CloudflareHostSignalingDaemon?
    @Published private(set) var cloudflarePresenceHosts: [String: CloudflareHostPresence] = [:]
    private var cloudflarePresenceTask: Task<Void, Never>?
    private var pendingSignalingBridge: SignalingUDPBridge?
    private var activeSignalingBridge: SignalingUDPBridge?
    @Published private(set) var tailscalePath: TailscalePath?
    private var tailscalePeerIP: String?
    private var tailscaleProbeTask: Task<Void, Never>?
    @Published private(set) var directAddresses: [String: String]
    @Published private(set) var lastEndpoints: [String: String] = [:]
    @Published private(set) var tailscaleAddresses: PairedTailscaleAddresses {
        didSet {
            if oldValue != tailscaleAddresses { defaults.set(tailscaleAddresses.endpoints, forKey: "pairedTailscaleAddresses") }
        }
    }
    private var found: [String: (RemoteDevice, String)] = [:]
    private var names: [String: String]
    @Published private(set) var connecting: String? {
        didSet {
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            guard oldValue != connecting, !interruptedApps.isEmpty else { return }
            // DNS resolution briefly clears connecting before starting QUIC.
            // Publish only the final state of this main-actor turn.
            Task { @MainActor [weak self] in
                guard let self, self.connected == nil else { return }
                if self.connecting == nil { self.retryApp = nil }
                for app in self.interruptedApps.values {
                    for id in app.windows {
                        app.proxy.channel.send(.init(kind: self.connecting == app.peer ? .reconnecting : .interrupted,
                                                     id: id, paused: true))
                    }
                }
            }
            #endif
        }
    }
    private var connectStarted: ContinuousClock.Instant?
    @Published private(set) var filesAllowed = false
    private var clipboardAllowed = false
    private var clipboardTimer: DispatchSourceTimer?
    private var lastClipboardChangeCount = NSPasteboard.general.changeCount
    private var hasSyncedCurrentClipboard = false
    private var clipboardSyncDelayUntil: ContinuousClock.Instant?
    @Published var pendingOpenFileURL: URL?
    @Published var fileTransferStatus: String?
    private var nextTransferID: UInt64 = 1
    private var incompatibleHosts = Set<String>()
    private var automaticHosts: AutomaticHostSelection {
        didSet {
            if oldValue.manualHosts != automaticHosts.manualHosts {
                defaults.set(automaticHosts.manualHosts.sorted(), forKey: "requiresManualPairing")
            }
        }
    }
    private var manualConnection = false
    private var allowsPairing = false
    private var pendingDirectAddress: (address: String, lan: String?, requiresEndpointMatch: Bool, resolved: Set<String>)?
    private var resolveTask: Task<Void, Never>?
    private var automaticTailscaleAttempt: String?
    private var resumableSessions: ResumableSessions {
        didSet {
            if oldValue != resumableSessions { defaults.set(resumableSessions.sessions, forKey: "resumableSessions") }
        }
    }
    private var lastDisconnectedHost: String?
    private(set) var activeApplications: [RemoteApp] = []
    private var catalogRefresh: [String: ContinuousClock.Instant] = [:]
    private var role: DeviceRole?
    private var screenObserver: NSObjectProtocol?
    private var pairingExpiry: Task<Void, Never>?
    private var presenceMonitor: NWPathMonitor?
    private var presenceFallback: Task<Void, Never>?
    @Published private var promptQueue: [PairingPrompt] = []
    private var approvedHostPeers: [String: ContinuousClock.Instant] = [:]

    var hasHostPairingRequest: Bool {
        (prompt?.host == true && (prompt?.secondsRemaining() ?? 0) > 0)
            || promptQueue.contains { $0.host && $0.secondsRemaining() > 0 }
    }

    init(profile: String, name: String, defaults: UserDefaults,
         localTailscaleIPv4: @escaping () -> String? = Tailscale.localIPv4) {
        self.profile = profile
        self.name = name
        self.defaults = defaults
        self.localTailscaleIPv4 = localTailscaleIPv4
        let relaySettings = defaults.dictionary(forKey: "crossNetworkRelay") as? [String: String]
        relay = RelayConfiguration(address: relaySettings?["address"] ?? "", id: relaySettings?["id"] ?? "")
        let signalingSettings = defaults.dictionary(forKey: "cloudflareSignaling") as? [String: String]
        cloudflareSignaling = CloudflareSignalingConfiguration(urlString: signalingSettings?["url"] ?? "",
                                                               token: signalingSettings?["token"])
        let savedPort = defaults.integer(forKey: "preferredHostUDPPort")
        preferredHostPort = savedPort > 0 ? UInt16(exactly: savedPort) : nil
        autoRouterPortMapping = defaults.object(forKey: "autoRouterPortMapping") as? Bool ?? true
        directAddresses = defaults.dictionary(forKey: "crossNetworkDirectAddresses") as? [String: String] ?? [:]
        tailscaleAddresses = PairedTailscaleAddresses(defaults.dictionary(forKey: "pairedTailscaleAddresses") as? [String: String] ?? [:])
        shareAppAudio = defaults.bool(forKey: "shareAppAudio")
        useVirtualDisplay = defaults.bool(forKey: "useVirtualDisplay")
        playAppAudio = defaults.bool(forKey: "playAppAudio")
        hostModels = defaults.dictionary(forKey: "pairedHostModels") as? [String: String] ?? [:]
        names = defaults.dictionary(forKey: "pairedDeviceNames") as? [String: String] ?? [:]
        automaticHosts = AutomaticHostSelection(manualHosts: Set(defaults.stringArray(forKey: "requiresManualPairing") ?? []))
        resumableSessions = ResumableSessions(defaults.dictionary(forKey: "resumableSessions") as? [String: String] ?? [:])
    }

    func start(role: DeviceRole?, keepTrustWhenInactive: Bool) {
        let needsHandle = role != nil || keepTrustWhenInactive
        guard role != self.role || needsHandle != (handle != nil) else { return }
        let connects = role?.connects == true
        if needsHandle, connects == (self.role?.connects == true), let handle, let context {
            self.role = role
            if role?.hosts == true { startHost(handle, context: context) } else { stopHost(handle) }
            return
        }
        pollTrust()
        stop()
        self.role = role
        guard needsHandle else { return }
        do {
            let trust = try CoreTrust(profile: profile)
            if trust.createdIdentity {
                names = [:]
                directAddresses = [:]
                tailscaleAddresses = PairedTailscaleAddresses()
                automaticHosts = AutomaticHostSelection(manualHosts: [])
                resumableSessions = ResumableSessions()
                hostModels = [:]
                defaults.removeObject(forKey: "pairedDeviceNames")
                defaults.removeObject(forKey: "crossNetworkDirectAddresses")
                model?.openWindowPeers = []
                model?.fileSharingPeers = []
                model?.remoteDesktopPeers = []
            }
            let context = Unmanaged.passRetained(EventContext(self, generation: generation, trust: trust)).toOpaque()
            let handle = trust.seed.withUnsafeBytes { bytes in
                trust.peers.withUnsafeBytes { peers in
                    sra_create_with_trust(bytes.bindMemory(to: UInt8.self).baseAddress,
                                          peers.bindMemory(to: UInt8.self).baseAddress, UInt(peers.count), { context, bytes, count in
                        guard let context, let bytes, count <= Int.max else { return -1 }
                        let owner = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
                        do {
                            try owner.trust.savePeers(Data(bytes: bytes, count: Int(count)))
                            DispatchQueue.main.async {
                                guard let session = owner.session, session.generation == owner.generation else { return }
                                session.pollTrust()
                            }
                            return 0
                        } catch {
                            return -1
                        }
                    }, { context, json, count in
                        guard let context, let json, count <= Int.max else { return }
                        let contextObject = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
                        let data = Data(bytes: json, count: Int(count))
                        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                        if message["event"] as? String == "reconnecting" {
                            contextObject.outgoingVideo.reset()
                        }
                        if message["event"] as? String == "reconnecting" ||
                           (message["data"] as? [String: Any])?["WindowCreate"] != nil {
                            contextObject.separateFrames()
                        }
                        DispatchQueue.main.async {
                            contextObject.session?.event(message, generation: contextObject.generation)
                        }
                    }, Self.experimentalRemoteWindows ? { context, window, width, height, rgba, count in
                        guard let context, let rgba, width > 0, height > 0, width <= 4096, height <= 2160,
                              count == UInt(width) * UInt(height) * 4 else { return }
                        let owner = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
                        let inbox = owner.frames
                        if inbox.append(window: window, frame: .init(bytes: Data(bytes: rgba, count: Int(count)),
                                                                    width: Int(width), height: Int(height))) {
                            DispatchQueue.main.async {
                                let frames = inbox.drain()
                                guard let session = owner.session, session.generation == owner.generation else { return }
                                for (window, frame) in frames {
                                    session.displayRemoteFrame(frame, window: window)
                                }
                            }
                        }
                    } : nil, context)
                }
            }
            guard let handle else {
                Unmanaged<EventContext>.fromOpaque(context).release()
                throw CoreError.failed
            }
            self.handle = handle
            self.context = context
            self.trust = trust
            guard configureRelay(relay, on: handle) else { throw CoreError.failed }
            var id = [UInt8](repeating: 0, count: 32)
            if sra_device_id(handle, &id) == 0 {
                deviceID = id.map { String(format: "%02x", $0) }.joined()
            }
            if Self.experimentalRemoteWindows {
                sra_set_owned_video_callback(handle) { context, window, width, height, codec, keyframe, data, count in
                    guard let data else { return }
                    guard let context, width > 0, height > 0, width <= 4096, height <= 2160,
                          count > 0, count <= UInt(4096 * 2160 * 4) else {
                        sra_release_video(data, count)
                        return
                    }
                    let owner = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
                    let receivedNs = DispatchTime.now().uptimeNanoseconds
                    guard let ticket = owner.outgoingVideo.reserve(window: window, keyframe: keyframe, resync: { [weak owner] in
                        DispatchQueue.main.async {
                            guard let owner, let session = owner.session, session.generation == owner.generation else { return }
                            session.sendRemoteCommand(["command": "resync", "window": window])
                        }
                    }) else {
                        sra_release_video(data, count)
                        return
                    }
                    let deadline = owner.mediaClock.deadline(pts: sra_media_time_us(), arrivalNs: receivedNs, video: window)
                    // The proxy writer may outlive the session. The final Data owner releases Rust memory.
                    let payload = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: data), count: Int(count),
                                       deallocator: .custom { pointer, length in
                        sra_release_video(pointer.assumingMemoryBound(to: UInt8.self), UInt(length))
                    })
                    let submit: @Sendable (VideoToolboxCodec.DisplayPacket?) -> Void = { packet in
                        DispatchQueue.main.async {
                            guard ticket.valid, let session = owner.session, session.generation == owner.generation else { return }
                            session.displayRemoteVideo(payload, prepared: packet, ticket: ticket, window: window,
                                                       width: Int(width), height: Int(height), codec: codec,
                                                       keyframe: keyframe, receivedNs: receivedNs, deadlineNs: deadline)
                        }
                    }
                    if owner.isDesktop(window) {
                        owner.desktopVideoQueue.async {
                            guard ticket.valid else { return }
                            submit(VideoToolboxCodec.DisplayPacket(payload, codec: codec))
                        }
                    } else {
                        submit(nil)
                    }
                }
                sra_set_audio_callback(handle) { context, instance, pcm, count in
                    guard let context, count == 0 || count == UInt(RemotePCM.byteCount) else { return }
                    let owner = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
                    if count == 0 {
                        owner.audio.append(instance: instance, packet: .stop)
                    } else if let pcm {
                        let target = owner.mediaClock.deadline(pts: sra_media_time_us(), arrivalNs: DispatchTime.now().uptimeNanoseconds)
                        owner.audio.append(instance: instance, packet: .pcm(Data(bytes: pcm, count: Int(count)), deadline: target))
                    }
                }
            }
            if Self.experimentalRemoteWindows && VideoToolboxCodec.isAvailable {
                _ = sra_set_video_decoder(handle, { context, op, opSize, body, bodySize, reply, replyContext in
                    guard let context, let op, let body, opSize <= 128,
                          bodySize <= VideoToolboxCodec.maxDecodeRequestBytes else { return -1 }
                    let eventContext = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
                    let operation = String(decoding: UnsafeBufferPointer(start: op, count: Int(opSize)), as: UTF8.self)
                    let request = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: body), count: Int(bodySize), deallocator: .none)
                    guard let bytes = eventContext.videoCodec.handleRequest(operation, body: request) else { return -1 }
                    if bytes.isEmpty { return 0 }
                    guard let reply else { return -1 }
                    return bytes.withUnsafeBytes {
                        reply(replyContext, $0.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count))
                    }
                }, context)
            }
            pollTrust()
            if role?.hosts == true { startHost(handle, context: context) }
            if connects { _ = sra_discover(handle, 1_500) }
            if screenObserver == nil {
                screenObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, Self.experimentalRemoteWindows, self.connected != nil, !self.reconnecting else { return }
                        self.sendClientDisplayMetrics()
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
            stop()
        }
    }

    private func startHost(_ handle: OpaquePointer, context: UnsafeMutableRawPointer) {
        guard !isHostStopping, let model else { return }
        let generation = self.generation
        hostBackend = MacHostBackend(model: model, localTailscaleIPv4: localTailscaleIPv4, audioEnabled: { [weak self] in
            self?.shareAppAudio == true
        }, virtualDisplayEnabled: Self.experimentalRemoteWindows && useVirtualDisplay, peerIsTrusted: { [weak self] peer in
            guard let self, self.generation == generation, let handle = self.handle else { return false }
            return sra_peer_is_trusted_for(handle, peer, true)
        })
        hostHandleBox.set(handle)
        let box = hostHandleBox
        if let mediaContext { hostBackend?.audioReader = mediaContext.hostAudio }
        hostBackend?.audioReady = {
            box.notifyAudioReady()
        }
        hostBackend?.frameReady = {
            // Notify Rust directly from the SCStream capture queue without hopping through MainActor.
            box.notifyFrameReady()
        }
        let platform: SraPlatformCallback = { context, op, opSize, body, bodySize, reply, replyContext in
            guard let context, let op, let body, opSize <= 128,
                  !Thread.isMainThread else { return -1 }
            let eventContext = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
            let operation = String(decoding: UnsafeBufferPointer(start: op, count: Int(opSize)), as: UTF8.self)
            if operation == "local_input_active" {
                if !HostLocalInput.isMonitoring {
                    DispatchQueue.main.async { HostLocalInput.startMonitoring() }
                }
                let active = CoreSession.experimentalRemoteWindows && HostLocalInput.isActive()
                let data = Data((active ? "true" : "false").utf8)
                guard let reply else { return -1 }
                return data.withUnsafeBytes {
                    reply(replyContext, $0.bindMemory(to: UInt8.self).baseAddress, UInt(data.count))
                }
            }
            if operation == "video_encode" || operation == "video_reset" {
                let maxSize = operation == "video_encode" ? VideoToolboxCodec.maxEncodeRequestBytes : 64 * 1024
                guard bodySize <= maxSize else { return -1 }
                let request = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: body), count: Int(bodySize), deallocator: .none)
                guard let bytes = eventContext.videoCodec.handleRequest(operation, body: request) else { return -1 }
                if bytes.isEmpty { return 0 }
                guard let reply else { return -1 }
                return bytes.withUnsafeBytes {
                    reply(replyContext, $0.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count))
                }
            }
            guard bodySize <= ((operation == "write_clipboard_utf8" || operation == "async_write_clipboard_utf8") ? 1_048_576 : 64 * 1024) else { return -1 }
            let request = Data(bytes: body, count: Int(bodySize))
            // Diagnostic events have no response payload. Never block the QUIC loop on logging.
            if operation == "video_send_stats" {
                if let stats = VideoSendStats.decode(request) {
                    StageDiagnostics.buffer.append(.host, .videoSend, send: stats)
                }
                return 0
            }
            if operation == "window_stage" {
                Task { @MainActor in
                    guard let session = eventContext.session, session.generation == eventContext.generation else { return }
                    _ = await session.hostBackend?.request(operation, body: request)
                }
                return 0
            }
            if operation.hasPrefix("async_") {
                guard let reply, let replyContext else { return -1 }
                if operation == "async_audio", let data = eventContext.hostAudio.read(request) {
                    data.withUnsafeBytes { bytes in
                        _ = reply(replyContext, bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count))
                    }
                    return 1
                }
                let token = UInt(bitPattern: replyContext)
                let name = String(operation.dropFirst(6))
                Task { @MainActor in
                    guard sra_platform_request_active(token) else { return }
                    let ticket = UnsafeMutableRawPointer(bitPattern: token)
                    guard let session = eventContext.session, session.generation == eventContext.generation,
                          let data = await session.hostBackend?.request(name, body: request) else {
                        _ = reply(ticket, nil, 1)
                        return
                    }
                    if data.count > 16_384 {
                        Task.detached {
                            data.withUnsafeBytes { bytes in
                                _ = reply(UnsafeMutableRawPointer(bitPattern: token), bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count))
                            }
                        }
                    } else {
                        data.withUnsafeBytes { bytes in
                            _ = reply(ticket, bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count))
                        }
                    }
                }
                return 1
            }
            let response = PlatformResponse()
            Task { @MainActor in
                if let session = eventContext.session, session.generation == eventContext.generation {
                    response.bytes = await session.hostBackend?.request(operation, body: request)
                }
                response.completed.signal()
            }
            response.completed.wait()
            guard let bytes = response.bytes else { return -1 }
            if bytes.isEmpty { return 0 }
            guard let reply else { return -1 }
            return bytes.withUnsafeBytes { reply(replyContext, $0.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count)) }
        }
        let preferredPort = preferredHostPort ?? (UInt16(exactly: defaults.integer(forKey: "lastHostUDPPort")) ?? 0)
        var result = sra_start_host(handle, preferredPort, name, platform, context)
        if result != 0 && preferredPort != 0 {
            result = sra_start_host(handle, 0, name, platform, context)
        }
        guard result == 0 else {
            hostBackend = nil
            error = CoreError.failed.localizedDescription
            return
        }
        sra_set_host_audio_allowed(handle, shareAppAudio)
        updateHostPolicies()
    }

    private func stopHost(_ handle: OpaquePointer) {
        hostHandleBox.set(nil)
        sharedFolders.removeAll()
        stopPresenceMonitor()
        stopRouterPortMapper()
        stopHostSignalingDaemon()
        if let token = prompt?.hostToken { _ = sra_pair_approve(handle, token, false) }
        for token in promptQueue.compactMap(\.hostToken) { _ = sra_pair_approve(handle, token, false) }
        pairingExpiry?.cancel()
        promptQueue.removeAll { $0.host }
        if prompt?.host == true { prompt = promptQueue.isEmpty ? nil : promptQueue.removeFirst() }
        _ = sra_stop_host(handle)
        let address = UInt(bitPattern: handle)
        enqueueHostTeardown {
            sra_wait_host_stopped(OpaquePointer(bitPattern: address))
        }
        approvedHostPeers = [:]
        hostBackend?.stop()
        hostBackend = nil
        hosting = false
        hostPort = nil
        hostPeers = []
    }

    private func enqueueHostTeardown(_ teardown: @escaping @Sendable () -> Void) {
        pendingHostTeardowns += 1
        hostTeardownQueue.async { [weak self] in
            teardown()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingHostTeardowns -= 1
                if !self.isHostStopping, self.role?.hosts == true,
                   let handle = self.handle, let context = self.context {
                    self.startHost(handle, context: context)
                }
            }
        }
    }

    func retryTailscaleHolePunch() {
        guard connectionRoute == .tailscale, let ip = tailscalePeerIP else { return }
        probeTailscalePath(peerIP: ip)
    }

    private func probeTailscalePath(peerIP: String) {
        tailscaleProbeTask?.cancel()
        tailscalePeerIP = peerIP
        tailscalePath = .probing
        let currentGeneration = generation
        tailscaleProbeTask = Task { [weak self] in
            let result = await Tailscale.probeDirectPath(peerIP: peerIP)
            await MainActor.run {
                guard let self, self.generation == currentGeneration,
                      self.connectionRoute == .tailscale, self.tailscalePeerIP == peerIP,
                      !Task.isCancelled else { return }
                self.tailscalePath = result
            }
        }
    }

    private func clearTailscaleProbe() {
        tailscaleProbeTask?.cancel()
        tailscaleProbeTask = nil
        tailscalePeerIP = nil
        tailscalePath = nil
    }

    func applyPreferredHostPort(_ port: UInt16?) {
        let normalized = (port ?? 0) == 0 ? nil : port
        guard normalized != preferredHostPort else { return }
        preferredHostPort = normalized
        if let normalized {
            defaults.set(Int(normalized), forKey: "preferredHostUDPPort")
        } else {
            defaults.removeObject(forKey: "preferredHostUDPPort")
        }
        if hosting, let handle {
            stopHost(handle)
        }
    }

    func applyRelay(_ configuration: RelayConfiguration?) -> Bool {
        guard configuration != relay else { return true }
        if let handle, !configureRelay(configuration, on: handle) { return false }
        relay = configuration
        defaults.set(configuration.map { ["address": $0.address, "id": $0.id] }, forKey: "crossNetworkRelay")
        return true
    }

    @discardableResult
    func applyCloudflareSignaling(_ configuration: CloudflareSignalingConfiguration?) -> Bool {
        guard configuration != cloudflareSignaling else { return true }
        cloudflareSignaling = configuration
        if let configuration {
            var dict = ["url": configuration.urlString]
            if let token = configuration.token { dict["token"] = token }
            defaults.set(dict, forKey: "cloudflareSignaling")
        } else {
            defaults.removeObject(forKey: "cloudflareSignaling")
            cloudflarePresenceTask?.cancel()
            cloudflarePresenceTask = nil
            cloudflarePresenceHosts = [:]
            publishDiscoveredHosts()
        }
        syncHostSignalingDaemon()
        if configuration != nil, role?.connects == true {
            refreshCloudflarePresence()
        }
        return true
    }

    func setAutoRouterPortMapping(_ enabled: Bool) {
        guard enabled != autoRouterPortMapping else { return }
        autoRouterPortMapping = enabled
        defaults.set(enabled, forKey: "autoRouterPortMapping")
        syncRouterPortMapper()
        hostSignalingDaemon?.updateMappedPublicEndpoint(routerPortMappingState.publicEndpoint)
    }

    private func syncRouterPortMapper() {
        routerPortMapper?.stop()
        routerPortMapper = nil
        guard hosting, autoRouterPortMapping, let port = hostPort else {
            routerPortMappingState = .idle
            return
        }
        routerPortMappingState = .mapping
        let currentGeneration = generation
        routerPortMapper = RouterPortMapper(internalPort: port) { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration,
                      self.hosting, self.autoRouterPortMapping, self.hostPort == port else { return }
                self.routerPortMappingState = state
                self.hostSignalingDaemon?.updateMappedPublicEndpoint(state.publicEndpoint)
            }
        }
    }

    private func stopRouterPortMapper() {
        routerPortMapper?.stop()
        routerPortMapper = nil
        routerPortMappingState = .idle
    }

    private func syncHostSignalingDaemon() {
        hostSignalingDaemon?.stop()
        hostSignalingDaemon = nil
        guard hosting, let port = hostPort, let config = cloudflareSignaling,
              let seed = trust?.seed, let identity = SignalingIdentity(seed: seed) else {
            hostSignalingState = .off
            return
        }
        hostSignalingState = .connecting
        let currentGeneration = generation
        hostSignalingDaemon = CloudflareHostSignalingDaemon(
            config: config,
            identity: identity,
            hostName: name,
            hostQuicPort: port,
            initialMappedEndpoint: routerPortMappingState.publicEndpoint
        ) { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration,
                      self.hosting, self.cloudflareSignaling == config else { return }
                self.hostSignalingState = state
            }
        }
    }

    private func stopHostSignalingDaemon() {
        hostSignalingDaemon?.stop()
        hostSignalingDaemon = nil
        hostSignalingState = .off
    }

    private func closeSignalingBridges(includeActive: Bool = true) {
        pendingSignalingBridge?.close()
        pendingSignalingBridge = nil
        if includeActive {
            activeSignalingBridge?.close()
            activeSignalingBridge = nil
            holePunchPeerEndpoint = nil
        }
    }

    private func configureRelay(_ configuration: RelayConfiguration?, on handle: OpaquePointer) -> Bool {
        if let configuration { return sra_set_relay(handle, configuration.address, configuration.id) == 0 }
        return sra_set_relay(handle, nil, nil) == 0
    }

    func connectManually(to device: RemoteDevice, directAddress: String? = nil, allowsLocalNetwork: Bool = true) {
        guard connected == nil, connecting == nil, !disconnecting else {
            error = String(localized: "Disconnect from the current Mac before connecting to another.")
            return
        }
        connect(device, manual: true, directAddress: directAddress, allowsLocalNetwork: allowsLocalNetwork)
    }

    func connectManually(to id: String, directAddress: String?) {
        connectManually(to: devices.first { $0.id == id } ?? RemoteDevice(id: id, name: displayName(id)),
                        directAddress: directAddress)
    }

    static func matchShortPairingPrefix(_ prefix: String, in candidateIDs: Set<String>,
                                        excluding ownID: String?) -> Result<String, ShortCodeMatchError> {
        let matches = candidateIDs.filter { $0 != ownID && $0.hasPrefix(prefix) }.sorted()
        if matches.count == 1, let match = matches.first {
            return .success(match)
        }
        return .failure(matches.isEmpty ? .notFound : .ambiguous)
    }

    enum ShortCodeMatchError: Error, Equatable {
        case notFound
        case ambiguous
    }

    func connectManuallyByIdentifier(_ rawIdentifier: String, directAddress: String?) {
        if let fullID = NetworkAddresses.deviceID(rawIdentifier) {
            connectManually(to: fullID, directAddress: directAddress)
            return
        }
        guard let prefix = NetworkAddresses.shortPairingPrefix(rawIdentifier),
              let config = cloudflareSignaling,
              let seed = trust?.seed,
              let identity = SignalingIdentity(seed: seed) else {
            error = CoreError.failed.localizedDescription
            return
        }
        guard connected == nil, connecting == nil, !disconnecting else {
            error = String(localized: "Disconnect from the current Mac before connecting to another.")
            return
        }

        let knownCandidates = Set(cloudflarePresenceHosts.keys)
            .union(devices.map(\.id))
            .union(paired.map(\.id))
        switch Self.matchShortPairingPrefix(prefix, in: knownCandidates, excluding: deviceID) {
        case .success(let matchedID):
            connectManually(to: matchedID, directAddress: directAddress)
            return
        case .failure(.ambiguous):
            error = String(localized: "Multiple Macs matched that short code. Enter more characters or choose the Mac from the list.")
            return
        case .failure(.notFound):
            break
        }

        let currentGeneration = generation
        let fallbackIDs = paired.map(\.id)
        let ownID = deviceID
        Task { [weak self] in
            let online = await CloudflareClientSignaling.discoverOnlineHosts(
                config: config,
                identity: identity,
                fallbackHostIDs: fallbackIDs,
                ownDeviceID: ownID
            )
            await MainActor.run {
                guard let self, self.generation == currentGeneration,
                      self.connected == nil, self.connecting == nil, !self.disconnecting else { return }
                for item in online.values where !item.name.isEmpty && self.names[item.hostID] != item.name {
                    self.names[item.hostID] = item.name
                }
                if self.cloudflarePresenceHosts != online {
                    self.cloudflarePresenceHosts = online
                    self.publishDiscoveredHosts()
                }
                let refreshedCandidates = Set(online.keys)
                    .union(self.devices.map(\.id))
                    .union(self.paired.map(\.id))
                switch Self.matchShortPairingPrefix(prefix, in: refreshedCandidates, excluding: self.deviceID) {
                case .success(let matchedID):
                    self.connectManually(to: matchedID, directAddress: directAddress)
                case .failure(.ambiguous):
                    self.error = String(localized: "Multiple Macs matched that short code. Enter more characters or choose the Mac from the list.")
                case .failure(.notFound):
                    self.error = String(localized: "No online Mac matched that short pairing code on the Signaling Worker.")
                }
            }
        }
    }

    func disconnect() {
        disconnect(pauseAutomaticConnections: true)
    }

    func disconnectForTermination() {
        disconnect(pauseAutomaticConnections: false)
    }

    private func disconnect(pauseAutomaticConnections: Bool) {
        if resolveTask != nil {
            resolveTask?.cancel()
            resolveTask = nil
            closeSignalingBridges(includeActive: false)
            if connected == nil {
                connecting = nil
                connectStarted = nil
                pendingDirectAddress = nil
                if pauseAutomaticConnections { automaticHosts.enabled = false }
                return
            }
        }
        guard let handle, connected != nil || connecting != nil, !disconnecting else { return }
        guard sra_client_send(handle, #"{"command":"disconnect"}"#) == 0 else {
            error = CoreError.failed.localizedDescription
            return
        }
        disconnecting = true
        sharedDrive.stop()
        stageLatency = nil
        stopRemoteAudio()
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        launchingProxyApps.removeAll()
        pendingQuitApps.removeAll()
        #endif
        if pauseAutomaticConnections { automaticHosts.enabled = false }
        clearPairingPrompt(.client)
    }

    func cancelPairing() {
        guard let prompt else { return }
        if prompt.host {
            answer(false)
        } else {
            StageDiagnostics.record(.client, .pairingDecision, .stopped)
            disconnect(pauseAutomaticConnections: false)
        }
    }

    func answer(_ approved: Bool) {
        guard let handle, let prompt, let token = prompt.hostToken else { return }
        guard prompt.secondsRemaining() > 0 else {
            expirePairingPrompts()
            return
        }
        if approved {
            approvedHostPeers[prompt.peer] = .now.advanced(by: PairingPrompt.lifetime)
            updateHostPolicy(for: prompt.peer)
        }
        clearPairingPrompt(prompt.id)
        let result = sra_pair_approve(handle, token, approved)
        StageDiagnostics.record(.host, .pairingDecision, approved ? .accepted : .declined,
                                code: Int(result))
        if result != 0 {
            approvedHostPeers.removeValue(forKey: prompt.peer)
            if approved { showPairingExpired() }
        }
    }

    private func clearPairingPrompt(_ id: PairingPrompt.ID) {
        promptQueue.removeAll { $0.id == id }
        if prompt?.id == id { prompt = promptQueue.isEmpty ? nil : promptQueue.removeFirst() }
        schedulePairingExpiry()
    }

    private func schedulePairingExpiry() {
        pairingExpiry?.cancel()
        let requests = [prompt].compactMap { $0 } + promptQueue
        guard let deadline = requests.filter({ $0.host }).map(\.deadline).min() else { return }
        pairingExpiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.expirePairingPrompts()
        }
    }

    private func expirePairingPrompts() {
        let now = ContinuousClock.now
        let expiredHosts = ([prompt].compactMap { $0 } + promptQueue).filter {
            $0.host && $0.secondsRemaining(at: now) == 0
        }
        for expired in expiredHosts {
            clearPairingPrompt(expired.id)
            StageDiagnostics.record(.host, .pairingDecision, .expired)
            showPairingExpired()
        }
    }

    private func showPairingExpired() {
        error = String(localized: "The pairing code expired. Start pairing again.")
    }

    func updateHostPolicies() {
        approvedHostPeers = approvedHostPeers.filter { $0.value > .now }
        for peer in Set(pairedClients.map(\.id)).union(approvedHostPeers.keys) {
            updateHostPolicy(for: peer)
        }
    }

    private func updateHostPolicy(for peer: String) {
        guard role?.hosts == true, let handle, let policy = model?.policy,
              let data = try? JSONSerialization.data(withJSONObject: policy.wireValue(for: peer)) else { return }
        hostBackend?.audioReader.invalidate()
        _ = sra_set_peer_policy(handle, peer, String(decoding: data, as: UTF8.self))
    }

    private func acceptWallpaper(_ payload: Any?, peer: String, hasApps: Bool) {
        guard Self.experimentalRemoteWindows, hasApps else { return }
        guard let preview = WallpaperPreview.decode(payload) else {
            // The host prewarms asynchronously. Never discard a good preview
            // because one catalog arrived before the image was ready.
            guard wallpaperRetry == nil, wallpaperRetries < 2 else { return }
            wallpaperRetries += 1
            let delay = wallpaperRetries == 1 ? 750 : 2_000
            wallpaperRetry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, self.connected == peer else { return }
                self.wallpaperRetry = nil
                self.requestCatalog()
            }
            return
        }
        wallpaperRetry?.cancel()
        wallpaperRetry = nil
        guard wallpapers[peer] != preview else { return }
        wallpapers[peer] = preview
        StageDiagnostics.record(.client, .wallpaperPreview, .ok)
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        for (id, app) in remoteWindows where windowSurfaces[id]?.parent == nil {
            if let desktop = desktopWindows[id] {
                desktop.updateWallpaper(preview)
            } else {
                proxies[app]?.proxy.channel.send(.init(kind: .wallpaper, id: id, wallpaper: preview))
            }
        }
        #endif
    }

    private func requestCatalog() {
        guard let handle, connected != nil, !disconnecting, !reconnecting else { return }
        _ = sra_client_send(handle, #"{"command":"list_apps"}"#)
    }

    private func refreshLibrary() {
        guard let handle else { return }
        let trusted = trust?.trustedIDs(for: .outbound) ?? []
        let now = ContinuousClock.now
        for device in devices where trusted.contains(device.id) && allowsCatalog(for: device.id) {
            let peer = device.id
            guard catalogRequests.count < 4 else { break }
            guard peer != connected, peer != connecting, catalogRequests[peer] == nil,
                  catalogRefresh[peer].map({ $0 <= now }) ?? true, let address = addresses[peer] else { continue }
            catalogRefresh[peer] = now.advanced(by: .seconds(15))
            if sra_fetch_catalog(handle, address, peer) == 0 {
                catalogRequests[peer] = device
            }
        }
    }

    func isCatalogAvailable(_ peer: String) -> Bool {
        (connected == peer && !disconnecting) ||
            (allowsCatalog(for: peer) && addresses[peer] != nil && library.availablePeers.contains(peer))
    }

    private func allowsCatalog(for peer: String) -> Bool {
        let disconnectedHost = disconnecting ? connected ?? connecting : lastDisconnectedHost
        return automaticHosts.allowsCatalog(for: peer, disconnectedHost: disconnectedHost)
    }

    func launch(_ app: RemoteApp) {
        guard canUseRemoteApp(app) else { return }
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        dockBackgroundApps.remove(app.id)
        let restored = restoreDetachedWindows(for: app.id)
        if focusProxy(for: app.id) || restored { return }
        if app.isRemoteDesktop {
            if let existing = desktopWindows.values.first {
                if existing.window?.isMiniaturized == true { existing.window?.deminiaturize(nil) }
                existing.showWindow(nil)
                existing.window?.makeKeyAndOrderFront(nil)
                NSApp.activate()
                return
            }
            StageDiagnostics.record(.client, .launchRequest)
            if !sendRemoteCommand(["command": "launch", "app": app.id]) {
                StageDiagnostics.record(.client, .launchResult, .failed)
            }
            return
        }
        // Keep the menu bar for a running windowless instance. A stale
        // proxy without a launch or an instance must not swallow a retry.
        if let proxy = proxies[app.id]?.proxy,
           launchingProxyApps.contains(app.id) || dockInstances.quitTarget(for: app.id) != nil {
            proxy.focus(window: 0)
            return
        }
        if let proxy = try? ensureProxy(for: app) {
            launchingProxyApps.insert(app.id)
            proxy.channel.send(.init(kind: .launching, id: 0))
        }
        #endif
        StageDiagnostics.record(.client, .launchRequest)
        if !sendRemoteCommand(["command": "launch", "app": app.id]) {
            StageDiagnostics.record(.client, .launchResult, .failed)
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            launchingProxyApps.remove(app.id)
            if !remoteWindows.values.contains(app.id) {
                proxies.removeValue(forKey: app.id)?.proxy.stop()
            }
            #endif
        }
    }

    func dockCatalog(selection: String?) -> DockHostCatalog {
        let current = connected.map { RemoteDevice(id: $0, name: displayName($0)) }
        return DockHostCatalog(selection: selection, paired: paired, discovered: devices, current: current,
                               activeApps: activeApplications,
                               disconnecting: disconnecting || reconnecting || !Self.experimentalRemoteWindows,
                               library: library)
    }

    var activeRemoteDesktopApp: RemoteApp? {
        guard Self.experimentalRemoteWindows, connected != nil, !disconnecting, !reconnecting else { return nil }
        return activeApplications.first(where: \.isRemoteDesktop)
    }

    func canUseRemoteApp(_ app: RemoteApp) -> Bool {
        Self.experimentalRemoteWindows && connected == app.device.id && !disconnecting && !reconnecting &&
            activeApplications.contains(app)
    }

    func canQuitDockApp(_ app: RemoteApp) -> Bool {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        return canUseRemoteApp(app) && dockInstances.quitTarget(for: app.id) != nil
        #else
        return false
        #endif
    }

    func canKeepDockAppInBackground(_ app: RemoteApp) -> Bool {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        return !app.isRemoteDesktop && canUseRemoteApp(app) && !dockBackgroundApps.contains(app.id) &&
            (dockInstances.quitTarget(for: app.id) != nil || windowSurfaces.values.contains { $0.app?.value == app.id })
        #else
        return false
        #endif
    }

    func keepDockAppInBackground(_ app: RemoteApp) {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        guard canKeepDockAppInBackground(app) else { return }
        dockBackgroundApps.insert(app.id)
        for instance in dockInstances.ownedInstances(for: app.id) {
            launchWatch.cancel(instance: instance)
        }
        for surface in windowSurfaces.values where surface.app?.value == app.id {
            detachProxy(surface.id)
        }
        #endif
    }

    func quitDockApp(_ app: RemoteApp) {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        guard canUseRemoteApp(app), let instance = dockInstances.quitTarget(for: app.id) else { return }
        dockBackgroundApps.remove(app.id)
        _ = restoreDetachedWindows(for: app.id, instance: instance)
        _ = focusProxy(for: app.id, instance: instance)
        requestAppQuit(instance)
        #endif
    }

    func openFile(_ url: URL, with app: RemoteApp) {
        guard connected == app.device.id, activeApplications.contains(app) else { return }
        guard filesAllowed else {
            error = Self.fileTransferError("file_sharing_disabled")
            return
        }
        let paths = RemoteFileDrop.regularFilePaths(from: [url])
        guard let path = paths.first else {
            error = Self.fileTransferError("not_a_regular_file")
            return
        }
        let transferID = nextTransferID
        nextTransferID += 1
        let ok = sendRemoteCommand([
            "command": "send_file",
            "transfer_id": transferID,
            "path": path,
            "name": url.lastPathComponent,
            "app": app.id,
            "action": "open_with_app",
        ])
        if ok {
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            dockBackgroundApps.remove(app.id)
            #endif
            fileTransferStatus = String(localized: "Sending \(url.lastPathComponent) to \(app.name)…")
        } else {
            fileTransferStatus = nil
            error = Self.fileTransferError("transfer_queue_full")
        }
    }

    func dropFiles(_ drop: RemoteFileDrop) {
        guard connected != nil else { return }
        guard filesAllowed else {
            error = Self.fileTransferError("file_sharing_disabled")
            return
        }
        var sent = 0
        var failed = 0
        for path in drop.paths {
            let url = URL(fileURLWithPath: path)
            let transferID = nextTransferID
            nextTransferID += 1
            let ok = sendRemoteCommand([
                "command": "send_file",
                "transfer_id": transferID,
                "path": path,
                "name": url.lastPathComponent,
                "window": drop.window.value,
                "drop_x": drop.x,
                "drop_y": drop.y,
                "action": "drop_on_window",
            ])
            if ok {
                sent += 1
                fileTransferStatus = String(localized: "Sending \(url.lastPathComponent)…")
            } else {
                failed += 1
            }
        }
        if failed > 0 {
            if sent == 0 {
                fileTransferStatus = nil
            }
            error = Self.fileTransferError("transfer_queue_full")
        }
    }

    private func applyFileEvent(_ payload: [String: Any]) {
        if let permission = payload["ClipboardPermission"] as? [String: Any],
           let allowed = permission["allowed"] as? Bool {
            setClipboardAllowed(allowed)
        } else if let permission = payload["FilePermission"] as? [String: Any],
           let allowed = permission["allowed"] as? Bool {
            filesAllowed = allowed
        } else if let result = payload["FileTransferResult"] as? [String: Any],
                  let ok = result["ok"] as? Bool {
            fileTransferStatus = nil
            if !ok {
                let reason = result["error"] as? String ?? "file_transfer_failed"
                error = Self.fileTransferError(reason)
            }
        }
    }

    private func setClipboardAllowed(_ allowed: Bool) {
        clipboardAllowed = allowed
        if allowed {
            lastClipboardChangeCount = NSPasteboard.general.changeCount
            hasSyncedCurrentClipboard = false
            startClipboardSyncTimer()
        } else {
            stopClipboardSyncTimer()
        }
    }

    private func startClipboardSyncTimer() {
        guard clipboardTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { _ = self?.syncLocalClipboardIfNeeded(forceInitial: false) }
        }
        timer.resume()
        clipboardTimer = timer
    }

    private func stopClipboardSyncTimer() {
        clipboardTimer?.cancel()
        clipboardTimer = nil
        clipboardSyncDelayUntil = nil
    }

    @discardableResult
    private func syncLocalClipboardIfNeeded(forceInitial: Bool) -> Bool {
        guard connected != nil, !disconnecting, !reconnecting, clipboardAllowed else { return false }
        let pasteboard = NSPasteboard.general
        let currentCount = pasteboard.changeCount
        guard currentCount != lastClipboardChangeCount || (forceInitial && !hasSyncedCurrentClipboard) else {
            return false
        }
        lastClipboardChangeCount = currentCount
        hasSyncedCurrentClipboard = true
        guard let text = pasteboard.string(forType: .string), !text.isEmpty, text.utf8.count <= 1_048_576 else {
            return false
        }
        guard let handle else { return false }
        var payload = text
        let submitted = payload.withUTF8 { sra_client_send_clipboard(handle, $0.baseAddress, UInt($0.count)) == 0 }
        if !submitted {
            lastClipboardChangeCount = -1
            hasSyncedCurrentClipboard = false
        }
        return submitted
    }

    private func applyRemoteClipboard(_ text: String) {
        guard connected != nil, !disconnecting, clipboardAllowed, text.utf8.count <= 1_048_576 else { return }
        let pasteboard = NSPasteboard.general
        if pasteboard.string(forType: .string) == text {
            lastClipboardChangeCount = pasteboard.changeCount
            hasSyncedCurrentClipboard = true
            return
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastClipboardChangeCount = pasteboard.changeCount
        hasSyncedCurrentClipboard = true
    }

    static func fileTransferError(_ reason: String) -> String {
        switch reason {
        case "file_sharing_disabled":
            return String(localized: "File sharing is turned off for this device on the Host. Enable it in Host Settings › Sharing.")
        case "file_too_large":
            return String(localized: "This file exceeds the 64 MB transfer limit.")
        case "not_a_regular_file":
            return String(localized: "Only individual files can be sent to a remote app.")
        case "target_window_unavailable":
            return String(localized: "The target remote window is no longer available.")
        case "application is not shared":
            return String(localized: "That application is no longer shared by the Host.")
        case "screen_recording_denied":
            return String(localized: "Host has not authorized Screen Recording.")
        case "virtual_display_unavailable", "virtual_display_accessibility_denied":
            return windowRejection(reason)
        case "transfer_queue_full":
            return String(localized: "Too many files were queued at once. Send fewer files at a time and try again.")
        default:
            return reason
        }
    }

    private func sendClientDisplayMetrics() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let width = UInt32(max(640, screen.frame.width.rounded()))
        let height = UInt32(max(480, screen.frame.height.rounded()))
        let scale = UInt32(max(1, min(3, screen.backingScaleFactor.rounded())))
        sendRemoteCommand(["command": "client_display", "width": width, "height": height, "scale": scale])
    }

    @discardableResult
    private func sendRemoteCommand(_ command: [String: Any]) -> Bool {
        guard let handle, connected != nil, !disconnecting, !reconnecting,
              let data = try? JSONSerialization.data(withJSONObject: command) else { return false }
        return sra_client_send(handle, String(decoding: data, as: UTF8.self)) == 0
    }

    private func sendInput(_ input: RemoteInput) {
        struct Command: Encodable {
            let command = "input"
            let event: RemoteInput
        }
        guard let handle, connected != nil, !disconnecting, !reconnecting,
              let data = try? JSONEncoder().encode(Command(event: input)) else { return }
        if sra_client_send(handle, String(decoding: data, as: UTF8.self)) != 0 {
            StageDiagnostics.record(.client, .inputRejected, .blocked)
        } else {
            let isDesktop: Bool
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            isDesktop = desktopWindows[input.window.value] != nil
            if isDesktop, input.event.pointer != nil {
                desktopPointerMoved = true
            }
            #else
            isDesktop = false
            #endif
            if isDesktop || (input.event.pointer.map({ $0.buttons != 0 }) ?? true) {
                // Keep Remote Desktop hover/moves and all drags, scrolling, and keyboard input responsive.
                mediaContext?.mediaClock.interact(window: input.window.value)
            }
        }
    }

    private func applyWindowEvent(_ payload: [String: Any]) {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        if let state = payload["AppStateChanged"] as? [String: Any], let running = state["running"] as? Bool,
           let instance = (state["instance"] as? [String: NSNumber])?["value"]?.uint64Value {
            let canQuit = state["can_quit"] as? Bool == true
            let appID = (state["app"] as? [String: String])?["value"]
            guard running else {
                dockInstances.remove(instance)
                launchWatch.cancel(instance: instance)
                #if DEBUG || SRA_EXPERIMENTAL_TRIAL
                if let appID, !remoteWindows.values.contains(appID) {
                    proxies.removeValue(forKey: appID)?.proxy.stop()
                }
                #endif
                return
            }
            if let app = appID {
                let effectiveCanQuit = canQuit || windowSurfaces.values.contains {
                    $0.instance?.value == instance && $0.canQuit == true
                }
                dockInstances.record(instance, app: app, canQuit: effectiveCanQuit)
                #if DEBUG || SRA_EXPERIMENTAL_TRIAL
                launchingProxyApps.remove(app)
                #endif
                if dockBackgroundApps.contains(app) || windowSurfaces.values.contains(where: {
                    $0.app?.value == app && $0.instance?.value == instance
                }) { return }
            }
            let token = launchWatch.launched(instance)
            StageDiagnostics.record(.client, .launchAcknowledged)
            Task { [weak self] in
                try? await Task.sleep(for: LaunchStageWatch.windowTimeout)
                guard let self, self.launchWatch.missingWindow(instance: instance, token: token) else { return }
                StageDiagnostics.record(.client, .windowTimeout, .timeout)
                #if DEBUG || SRA_EXPERIMENTAL_TRIAL
                if let appID, let proxy = self.proxies[appID]?.proxy {
                    // Windowless / menu-bar-only launch (e.g. Preview): stop bouncing and keep Dock icon alive
                    // so clicking it switches the top menu bar until a window or dialog is created.
                    proxy.channel.send(.init(kind: .stopLaunching, id: 0))
                    return
                }
                #endif
                let message = String(localized: "The app opened on the Host, but no shareable window was found.")
                if !RemoteAppClose.noWindowChoices(canQuit: canQuit).isEmpty {
                    self.offerAppClose(message: message, instance: instance, canQuit: true, keepRunning: {})
                } else {
                    self.error = message
                }
            }
        } else if let result = payload["AppQuitResult"] as? [String: Any],
                  let instance = (result["instance"] as? [String: NSNumber])?["value"]?.uint64Value,
                  let requested = result["requested"] as? Bool {
            StageDiagnostics.record(.client, .quitResult, requested ? .accepted : .declined)
            let pendingApp = pendingQuitApps.removeValue(forKey: instance)
            if requested {
                if let appID = pendingApp ?? dockInstances.appID(for: instance),
                   !remoteWindows.values.contains(appID) {
                    proxies.removeValue(forKey: appID)?.proxy.stop()
                }
            } else {
                error = String(localized: "The Host did not accept the request to quit this application.")
            }
        } else if let raw = payload["WindowCreate"], let data = try? JSONSerialization.data(withJSONObject: raw),
                  let surface = try? JSONDecoder().decode(RemoteSurface.self, from: data) {
            let id = surface.id
            dockInstances.record(surface)
            let previous = windowSurfaces[id]
            if reconnectSnapshot?.retain(surface, matching: previous) == true {
                windowSurfaces[id] = surface
                detachedWindows.update(surface)
                if let desktop = desktopWindows[id] {
                    desktop.updateSurface(surface, localIME: remoteWindowContext)
                    return
                }
                if let app = remoteWindows[id] {
                    proxies[app]?.proxy.channel.send(.init(kind: .updateSurface, id: id, surface: surface,
                                                           localIME: remoteWindowContext))
                    return
                }
                if reconnectMinimized.contains(id) { return }
            } else if reconnectSnapshot?.missing.contains(id) == true {
                forgetRemoteWindow(id)
            }
            if reconnecting, detachedWindows.refreshIfMatching(surface) {
                windowSurfaces[id] = surface
                reconnectMinimized.insert(id)
                launchWatch.cancel(instance: surface.instance?.value)
                return
            }
            guard remoteWindows[id] == nil, pendingWindows.count < 8 else { return }
            windowSurfaces[surface.id] = surface
            if let app = surface.app?.value, dockBackgroundApps.contains(app) {
                launchWatch.cancel(instance: surface.instance?.value)
                detachedWindows.insert(surface)
                if reconnecting { reconnectMinimized.insert(id) }
                sendRemoteCommand(["command": "minimize", "window": id])
                return
            }
            pendingWindows[surface.id] = (surface, nil, nil)
            launchWatch.cancel(instance: surface.instance?.value)
            StageDiagnostics.record(.client, .windowCreate, window: id)
            openPendingWindow(id)
        } else if let destroy = payload["WindowDestroy"] as? [String: Any],
                  let id = (destroy["window"] as? [String: NSNumber])?["value"]?.uint64Value {
            StageDiagnostics.record(.client, .windowClosed, .destroy, window: id)
            forgetRemoteWindow(id)
        } else if let minimize = payload["WindowMinimize"] as? [String: Any],
                  let id = (minimize["window"] as? [String: NSNumber])?["value"]?.uint64Value,
                  remoteWindows[id] == nil, let surface = windowSurfaces[id] {
            // A resumed session reports windows this device had closed; keep them closed until relaunched.
            _ = launchWatch.end(window: id)
            pendingWindows.removeValue(forKey: id)
            detachedWindows.insert(surface)
        } else if let move = payload["WindowMove"] as? [String: Any],
                  let id = (move["window"] as? [String: NSNumber])?["value"]?.uint64Value,
                  let bounds = move["bounds"] as? [String: Int],
                  let bx = bounds["x"], let by = bounds["y"],
                  let existing = windowSurfaces[id]?.bounds {
            let nextBounds = RemoteSurface.Bounds(x: bx, y: by, width: bounds["width"] ?? existing.width,
                                                  height: bounds["height"] ?? existing.height)
            pendingWindows[id]?.surface.bounds = nextBounds
            windowSurfaces[id]?.bounds = nextBounds
            detachedWindows.resize(id, bounds: nextBounds)
            if let desktop = desktopWindows[id], let updated = windowSurfaces[id] {
                desktop.updateSurface(updated, localIME: remoteWindowContext)
            } else if let app = remoteWindows[id], let updated = windowSurfaces[id] {
                proxies[app]?.proxy.channel.send(.init(kind: .updateSurface, id: id, surface: updated,
                                                       localIME: remoteWindowContext))
            }
        } else if let resize = payload["WindowResize"] as? [String: Any],
                  let id = (resize["window"] as? [String: NSNumber])?["value"]?.uint64Value,
                  let bounds = resize["bounds"] as? [String: Int], let w = bounds["width"], let h = bounds["height"] {
            let requestID = (resize["request_id"] as? NSNumber)?.uint64Value
            if let requestID, requestID != 0 {
                guard resizeRequests[id] == requestID else { return }
                resizeRequests[id] = nil
            }
            let bx = bounds["x"] ?? windowSurfaces[id]?.bounds?.x
            let by = bounds["y"] ?? windowSurfaces[id]?.bounds?.y
            let nextBounds = RemoteSurface.Bounds(x: bx, y: by, width: w, height: h)
            pendingWindows[id]?.surface.bounds = nextBounds
            windowSurfaces[id]?.bounds = nextBounds
            detachedWindows.resize(id, bounds: nextBounds)
            if let desktop = desktopWindows[id] {
                desktop.resize(nextBounds, requestID: requestID, updatedSurface: windowSurfaces[id],
                               localIME: remoteWindowContext)
            } else if let app = remoteWindows[id] {
                proxies[app]?.proxy.channel.send(.init(kind: .resize, id: id, surface: windowSurfaces[id],
                                                       width: w, height: h, localIME: remoteWindowContext,
                                                       resizeRequestID: requestID))
            }
        } else if let raw = payload["WindowContext"], let data = try? JSONSerialization.data(withJSONObject: raw),
                  data.count < 60_000, let context = try? JSONDecoder().decode(RemoteWindowContext.self, from: data),
                  let app = remoteWindows[context.window.value], activeProxyWindows.contains(context.window.value) {
            if let desktop = desktopWindows[context.window.value] {
                desktop.updateContext(context)
            } else {
                proxies[app]?.proxy.channel.send(.init(kind: .context, id: context.window.value, context: context))
            }
        } else if payload["SessionReady"] != nil, reconnecting {
            finishWindowReconnect()
        } else if let rejection = payload["RequestRejected"] as? [String: Any],
                  let reason = rejection["reason"] as? String, !reason.isEmpty {
            switch reason {
            case "application is not shared", "too many app instances in this session", "existing_window_access_required":
                StageDiagnostics.record(.client, .launchResult, .policy)
                cleanupRejectedLaunchProxies()
            case "platform could not launch application":
                StageDiagnostics.record(.client, .launchResult, .failed)
                cleanupRejectedLaunchProxies()
            case "screen_recording_denied":
                StageDiagnostics.record(.client, .launchResult, .permission)
                cleanupRejectedLaunchProxies()
            case "virtual_display_unavailable", "virtual_display_accessibility_denied":
                StageDiagnostics.record(.client, .launchResult, .virtual_display)
                cleanupRejectedLaunchProxies()
            case "local_input_active", "input_target_unavailable":
                StageDiagnostics.record(.client, .inputRejected, .init(sanitizing: reason))
            case let reason where reason.hasPrefix("input_target_unavailable:"):
                let category = String(reason.dropFirst("input_target_unavailable:".count))
                StageDiagnostics.record(.client, .inputRejected, .init(sanitizing: category))
            default: break
            }
            switch reason {
            case "local_input_active", "local_input_resumed":
                remoteInputPaused = reason == "local_input_active" && !activeProxyWindows.isEmpty
                for id in activeProxyWindows {
                    if let desktop = desktopWindows[id] {
                        desktop.setInputPaused(remoteInputPaused)
                    } else if let app = remoteWindows[id] {
                        proxies[app]?.proxy.channel.send(.init(kind: .inputPaused, id: id, paused: remoteInputPaused))
                    }
                }
            default: error = Self.windowRejection(reason)
            }
        }
        #endif
    }

    static func windowRejection(_ reason: String, bundle: Bundle = .main) -> String {
        switch reason {
        case "existing_window_access_required":
            return String(localized: "The app reused an existing window. To share it, enable access to open windows for this device in the Host’s Sharing settings.", bundle: bundle)
        case "platform could not launch application":
            return String(localized: "The Host could not identify a window for this launch. Try opening the app again.", bundle: bundle)
        case "screen_recording_denied": return String(localized: "Host has not authorized Screen Recording.", bundle: bundle)
        case "virtual_display_unavailable":
            return String(localized: "The Host could not create an independent virtual display. The app was not opened on a physical display.", bundle: bundle)
        case "virtual_display_accessibility_denied":
            return String(localized: "The Host has not authorized Accessibility to place windows on the virtual display. The app was not opened on a physical display.", bundle: bundle)
        case "input_target_unavailable":
            return String(localized: "Input was not sent because the Host could not verify the target window.", bundle: bundle)
        case "input_target_unavailable:no_ax_window":
            return String(localized: "Input was not sent: the Host could not identify an Accessibility window.", bundle: bundle)
        case "input_target_unavailable:held_input":
            return String(localized: "Input was not sent: a key or mouse button was still held on the previous target.", bundle: bundle)
        case "input_target_unavailable:not_focused":
            return String(localized: "Input was not sent: the target window was not focused on the Host.", bundle: bundle)
        case "input_target_unavailable:focus_not_confirmed":
            return String(localized: "Input was not sent: the Host could not confirm focus after raising the target window.", bundle: bundle)
        case "input_target_unavailable:menu_recheck":
            return String(localized: "Input was not sent: the Host could not verify the menu action.", bundle: bundle)
        case "input_target_unavailable:text_recheck":
            return String(localized: "Input was not sent: the Host could not verify the editable text target.", bundle: bundle)
        default: return reason
        }
    }

    private func displayRemoteVideo(_ data: Data, prepared: VideoToolboxCodec.DisplayPacket?, ticket: VideoBacklog.Ticket, window: UInt64, width: Int, height: Int, codec: UInt8, keyframe: Bool, receivedNs: UInt64, deadlineNs deadline: UInt64) {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        guard connected != nil, !disconnecting, reconnectSnapshot?.missing.contains(window) != true else { return }
        if remoteWindows[window] == nil, pendingWindows[window] != nil {
            openPendingWindow(window)
        }
        if let desktop = desktopWindows[window] {
            if launchWatch.end(window: window) { recordFirstFrame(window) }
            // The first packet may arrive before WindowCreate has registered the desktop.
            guard let packet = prepared ?? VideoToolboxCodec.DisplayPacket(data, codec: codec) else {
                desktop.requestResync?()
                return
            }
            let now = DispatchTime.now().uptimeNanoseconds
            let arrival = min(now, receivedNs)
            let lateUs = UInt32(clamping: (now - min(now, deadline)) / 1_000)
            let behind = ProxyChannel.shouldCatchUp(queuedUs: lateUs, hasNewer: ticket.hasNewer)
            let busy = desktop.videoRendererBusy
            desktop.displayVideo(packet, width: width, height: height, codec: codec, keyframe: keyframe,
                                 decodeOnly: behind, deadlineNs: deadline) { [weak self, weak desktop] submitted in
                _ = ticket
                guard let self, let desktop, self.desktopWindows[window] === desktop else { return }
                let finished = DispatchTime.now().uptimeNanoseconds
                desktop.videoQueueUs = UInt32(clamping: (finished - arrival) / 1_000)
                if let quality = desktop.qualityMeter.sample(arrival: arrival, now: finished, deadline: deadline,
                                                             presented: submitted, rendererBusy: busy),
                   !self.reconnecting, !self.disconnecting {
                    self.sendRemoteCommand(quality.command(window: window))
                }
                if let report = desktop.videoMeter.sample(arrival: arrival, now: finished, submitted: submitted,
                                                          latency: desktop.stageLatency, rendererUs: (finished - now) / 1_000) {
                    desktop.reportVideoFlow(report)
                }
            }
            return
        }
        if let app = remoteWindows[window] {
            if launchWatch.end(window: window) { recordFirstFrame(window) }
            proxies[app]?.proxy.channel.displayVideo(data, ticket: ticket, id: window, width: width, height: height,
                                                     codec: codec, keyframe: keyframe, receivedNs: receivedNs, deadlineNs: deadline)
        }
        #endif
    }

    private func displayRemoteFrame(_ frame: RemoteFrameInbox.Frame, window: UInt64) {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        guard connected != nil, !disconnecting, reconnectSnapshot?.missing.contains(window) != true else { return }
        if let desktop = desktopWindows[window] {
            if launchWatch.end(window: window) { recordFirstFrame(window) }
            desktop.display(frame.bytes, width: frame.width, height: frame.height)
        } else if let app = remoteWindows[window] {
            if launchWatch.end(window: window) { recordFirstFrame(window) }
            proxies[app]?.proxy.channel.display(frame, id: window)
        } else if pendingWindows[window] != nil {
            pendingWindows[window]?.frame = frame
            openPendingWindow(window)
        }
        #endif
    }

    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
    private func focusProxy(for app: String, instance: UInt64? = nil) -> Bool {
        guard let proxy = proxies[app]?.proxy else { return false }
        let windows = remoteWindows.keys.filter {
            remoteWindows[$0] == app && (instance == nil || windowSurfaces[$0]?.instance?.value == instance)
        }
        guard let id = windows.filter({ activeProxyWindows.contains($0) }).min() ?? windows.min() else { return false }
        proxy.focus(window: id)
        return true
    }

    private func restoreDetachedWindows(for app: String, instance: UInt64? = nil) -> Bool {
        let surfaces = detachedWindows.take(appID: app, instance: instance)
        for surface in surfaces {
            pendingWindows[surface.id] = (surface, nil, nil)
            openPendingWindow(surface.id)
        }
        return !surfaces.isEmpty
    }

    private func recordFirstFrame(_ id: UInt64) {
        StageDiagnostics.record(.client, .firstFrameDecoded, window: id)
        if error == String(localized: "A window was found, but no picture has arrived yet.") {
            error = nil
        }
    }

    private func watchFirstFrame(window id: UInt64, instance: UInt64?) {
        let token = launchWatch.found(window: id, instance: instance)
        let currentGeneration = generation
        Task { [weak self] in
            for (index, delay) in LaunchStageWatch.firstFrameResyncDelays.enumerated() {
                try? await Task.sleep(for: delay)
                guard let self, self.generation == currentGeneration, !self.reconnecting,
                      self.activeProxyWindows.contains(id),
                      self.launchWatch.missingFrame(window: id, token: token) else { return }
                let attempt = index + 1
                StageDiagnostics.record(.client, .firstFrameResync, window: id, count: attempt)
                self.sendRemoteCommand(["command": "resync", "window": id])
            }
            try? await Task.sleep(for: LaunchStageWatch.firstFrameTimeoutRemainder)
            guard let self, self.generation == currentGeneration, !self.reconnecting,
                  self.activeProxyWindows.contains(id) else { return }
            self.launchWatch.reportFrameTimeout(window: id, token: token) {
                StageDiagnostics.record(.client, .firstFrameTimeout, .timeout, window: id)
                if let desktop = self.desktopWindows[id] {
                    desktop.showFrameFailure { [weak self] in
                        guard let self, !self.reconnecting, self.launchWatch.isWaiting(for: id),
                              self.activeProxyWindows.contains(id) else { return }
                        self.watchFirstFrame(window: id, instance: self.windowSurfaces[id]?.instance?.value)
                        self.sendRemoteCommand(["command": "resync", "window": id])
                    }
                } else if let app = self.remoteWindows[id] {
                    self.proxies[app]?.proxy.channel.send(.init(kind: .frameFailed, id: id))
                }
            }
        }
    }

    private func cleanupRejectedLaunchProxies() {
        for appID in launchingProxyApps {
            if !remoteWindows.values.contains(appID) {
                proxies.removeValue(forKey: appID)?.proxy.stop()
            }
        }
        launchingProxyApps.removeAll()
    }

    // Keep the existing UI only. No events from an expired session may reach
    // a subsequent session, even if the host reuses a window identifier.
    private func preserveInterruptedWindows(peer: String) {
        for (appID, entry) in Array(proxies) {
            let ids = remoteWindows.keys.filter { remoteWindows[$0] == appID }
            let main = Set(ids.filter { windowSurfaces[$0]?.parent == nil })
            guard !main.isEmpty else { continue }
            proxies.removeValue(forKey: appID)
            interruptedApps[entry.token] = InterruptedApp(peer: peer, appID: appID, proxy: entry.proxy, windows: main)
            for id in ids {
                entry.proxy.channel.send(.init(kind: main.contains(id) ? .interrupted : .close, id: id))
            }
        }
    }

    private func clearInterruptedWindows() {
        for app in interruptedApps.values { app.proxy.stop() }
        interruptedApps.removeAll()
        retryApp = nil
    }

    private func interruptedEvent(_ message: ProxyMessage, token: UUID, app: InterruptedApp) {
        switch message.kind {
        case .close, .quitApp:
            if message.kind == .close {
                interruptedApps[token]?.windows.remove(message.id)
                if interruptedApps[token]?.windows.isEmpty == false { return }
            }
            interruptedApps.removeValue(forKey: token)?.proxy.stop()
            if retryApp?.appID == app.appID { retryApp = nil }
        case .retryConnection:
            guard app.windows.contains(message.id), connected == nil, connecting == nil, !disconnecting,
                  let device = paired.first(where: { $0.id == app.peer }) else {
                app.proxy.channel.send(.init(kind: .interrupted, id: message.id))
                return
            }
            retryApp = (app.peer, app.appID)
            connectManually(to: device)
            if connecting == nil {
                retryApp = nil
                app.proxy.channel.send(.init(kind: .interrupted, id: message.id))
            }
        default: break
        }
    }

    private func ensureProxy(for app: RemoteApp) throws -> RemoteProxy {
        if let existing = proxies[app.id]?.proxy { return existing }
        let token = UUID()
        let proxy = try RemoteProxy(app: app) { [weak self] message in
            guard let self else { return }
            if let interrupted = self.interruptedApps[token] {
                self.interruptedEvent(message, token: token, app: interrupted)
                return
            }
            guard self.proxies[app.id]?.token == token else { return }
            self.proxyEvent(message, appID: app.id)
        } ended: { [weak self] in
            guard let self else { return }
            if let interrupted = self.interruptedApps.removeValue(forKey: token) {
                if self.retryApp?.appID == interrupted.appID { self.retryApp = nil }
                return
            }
            guard self.proxies[app.id]?.token == token else { return }
            self.proxies.removeValue(forKey: app.id)
            for id in self.remoteWindows.keys.filter({ self.remoteWindows[$0] == app.id }) {
                StageDiagnostics.record(.client, .windowClosed, .proxy_exit, window: id)
                _ = self.launchWatch.end(window: id)
                self.remoteWindows.removeValue(forKey: id)
                self.windowLatencyThrottles.removeValue(forKey: id)
                self.deactivateProxy(id)
                if app.isRemoteDesktop {
                    let instance = self.windowSurfaces.removeValue(forKey: id)?.instance?.value
                    self.detachedWindows.remove(id)
                    if !self.reconnecting, let instance {
                        self.sendRemoteCommand(["command": "quit", "instance": instance])
                    }
                } else {
                    if let surface = self.windowSurfaces[id] { self.detachedWindows.insert(surface) }
                    if self.reconnecting { self.reconnectMinimized.insert(id) }
                    self.sendRemoteCommand(["command": "minimize", "window": id])
                }
            }
        }
        proxies[app.id] = (token, proxy)
        return proxy
    }

    private func openPendingWindow(_ id: UInt64) {
        guard !reconnecting, let (surface, pendingFrame, latency) = pendingWindows[id],
              let app = activeApplications.first(where: { $0.id == surface.app?.value }) else { return }
        pendingWindows.removeValue(forKey: id)
        if surface.isRemoteDesktop && surface.parent == nil {
            openInProcessDesktopWindow(id: id, surface: surface, app: app, pendingFrame: pendingFrame, latency: latency)
            return
        }
        do {
            let proxy = try ensureProxy(for: app)
            launchingProxyApps.remove(app.id)
            remoteWindows[id] = app.id
            StageDiagnostics.record(.client, .proxyOpened, window: id)
            if latency != nil {
                _ = windowLatencyThrottles[id, default: LatencyThrottle()].allowsUpdate(at: .now)
            }
            if surface.parent == nil { proxy.yieldActivation() }
            let channel = proxy.channel
            channel.send(.init(kind: .open, id: id, surface: surface, localIME: remoteWindowContext,
                               paused: remoteInputPaused, latency: latency, showLatencyOverlay: showLatencyOverlay,
                               syncSize: remoteWindowResize, wallpaper: surface.parent == nil ? wallpapers[app.device.id] : nil,
                               hostName: app.device.name, hostModel: hostModels[app.device.id], appName: app.name,
                               animateEntry: firstWindowTransition.claim(isChild: surface.parent != nil)))
            if let frame = pendingFrame {
                recordFirstFrame(id)
                channel.display(frame, id: id)
            } else {
                watchFirstFrame(window: id, instance: surface.instance?.value)
            }
            activeProxyWindows.insert(id)
            sendRemoteCommand(["command": "restore", "window": id])
        } catch {
            StageDiagnostics.record(.client, .proxyFailed, window: id, code: (error as NSError).code)
            self.error = error.localizedDescription
        }
    }

    /// Hosts the full Remote Desktop window directly in SRA's main process so it shares SRA's own app icon
    /// (no duplicate "Screen Sharing.app" in Dock/Cmd+Tab) and renders 60 FPS hardware video with zero pipe copies.
    private func openInProcessDesktopWindow(
        id: UInt64,
        surface: RemoteSurface,
        app: RemoteApp,
        pendingFrame: RemoteFrameInbox.Frame?,
        latency: StageLatency?
    ) {
        let desktop = RemoteWindow(
            surface: surface,
            wallpaper: wallpapers[app.device.id],
            hostName: app.device.name,
            hostModel: hostModels[app.device.id],
            appName: app.name,
            animateEntry: firstWindowTransition.claim(isChild: false),
            deliver: { [weak self] input in
                guard let self, !self.reconnecting, !self.launchWatch.isWaiting(for: id),
                      input.window.value == id,
                      !input.event.requiresWindowContext || (self.remoteWindowContext && !self.remoteInputPaused) else { return }
                self.sendInput(input)
            },
            onDropFiles: { [weak self] drop in
                guard let self, !self.reconnecting, !self.launchWatch.isWaiting(for: id) else { return }
                self.dropFiles(drop)
            },
            localIME: remoteWindowContext,
            requestResize: remoteWindowResize ? { [weak self] bounds, requestID in
                guard let self, !self.reconnecting, !self.launchWatch.isWaiting(for: id),
                      self.remoteWindowResize, self.activeProxyWindows.contains(id) else { return }
                let command: [String: Any] = [
                    "command": "resize_window",
                    "window": id,
                    "width": bounds.width,
                    "height": bounds.height,
                    "request_id": requestID,
                ]
                if self.sendRemoteCommand(command) {
                    self.resizeRequests[id] = requestID
                }
            } : nil
        )
        desktop.reportFlow = { flow in
            StageDiagnostics.buffer.append(.client, flow.dragSent == nil ? .videoFlow : .dragFlow,
                                           window: id, flow: flow)
        }
        desktop.setInputPaused(remoteInputPaused)
        desktop.updateLatency(latency)
        desktop.setLatencyOverlayVisible(showLatencyOverlay)
        desktop.requestTextContext = { [weak self] request in
            guard let self, !self.reconnecting, !self.launchWatch.isWaiting(for: id),
                  self.remoteWindowContext, self.activeProxyWindows.contains(id) else { return }
            var command: [String: Any] = ["command": "window_context", "window": id]
            if UUID(uuidString: request) != nil { command["request_id"] = request }
            self.sendRemoteCommand(command)
        }
        desktop.requestResync = { [weak self] in
            guard let self, !self.reconnecting else { return }
            _ = self.sendRemoteCommand(["command": "resync", "window": id])
        }
        desktop.onBeforePaste = { [weak self] in
            guard let self else { return }
            if self.syncLocalClipboardIfNeeded(forceInitial: true) {
                self.clipboardSyncDelayUntil = ContinuousClock.now.advanced(by: .milliseconds(40))
            }
        }
        desktop.didBecomeKey = { [weak self] in
            guard let self, !self.reconnecting else { return }
            self.activeProxyWindows.insert(id)
            self.sendRemoteCommand(["command": "focus", "window": id])
        }
        desktop.didSetMinimized = { [weak self] minimized in
            guard let self else { return }
            if minimized {
                self.deactivateProxy(id)
                if self.reconnecting { self.reconnectMinimized.insert(id) }
                self.sendRemoteCommand(["command": "minimize", "window": id])
            } else {
                self.activeProxyWindows.insert(id)
                self.reconnectMinimized.remove(id)
                self.desktopWindows[id]?.setInputPaused(self.remoteInputPaused)
                self.sendRemoteCommand(["command": "restore", "window": id])
            }
        }
        let closeDesktop: () -> Void = { [weak self] in
            guard let self else { return }
            let instance = self.windowSurfaces[id]?.instance?.value
                ?? self.dockInstances.quitTarget(for: app.id)
            self.forgetRemoteWindow(id)
            if !self.reconnecting, let instance {
                self.sendRemoteCommand(["command": "quit", "instance": instance])
            }
        }
        desktop.requestClose = closeDesktop
        desktop.didClose = closeDesktop

        desktopWindows[id] = desktop
        mediaContext?.setDesktop(id, active: true)
        remoteWindows[id] = app.id
        StageDiagnostics.record(.client, .proxyOpened, window: id)
        if latency != nil {
            _ = windowLatencyThrottles[id, default: LatencyThrottle()].allowsUpdate(at: .now)
        }
        desktop.showWindow(nil)
        desktop.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if let frame = pendingFrame {
            recordFirstFrame(id)
            desktop.display(frame.bytes, width: frame.width, height: frame.height)
        } else {
            watchFirstFrame(window: id, instance: surface.instance?.value)
        }
        activeProxyWindows.insert(id)
        sendRemoteCommand(["command": "restore", "window": id])
        startDesktopCursorPollIfNeeded()
    }

    private func startDesktopCursorPollIfNeeded() {
        guard desktopCursorPollTask == nil, !desktopWindows.isEmpty else { return }
        desktopCursorPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(220))
                guard let self, !Task.isCancelled else { return }
                guard !self.desktopWindows.isEmpty else {
                    self.desktopCursorPollTask = nil
                    return
                }
                guard self.desktopPointerMoved, !self.reconnecting, !self.disconnecting,
                      self.remoteWindowContext else { continue }
                self.desktopPointerMoved = false
                for (id, win) in self.desktopWindows
                where win.window?.isKeyWindow == true && win.acceptsRemoteInteraction && self.activeProxyWindows.contains(id) {
                    self.sendRemoteCommand(["command": "window_context", "window": id])
                }
            }
        }
    }

    private func forgetRemoteWindow(_ id: UInt64) {
        _ = launchWatch.end(window: id)
        windowSurfaces.removeValue(forKey: id)
        detachedWindows.remove(id)
        reconnectSnapshot?.remove(id)
        reconnectMinimized.remove(id)
        removeRemoteWindow(id)
    }

    private func finishWindowReconnect() {
        guard let snapshot = reconnectSnapshot, !disconnecting else { return }
        for id in snapshot.missing { forgetRemoteWindow(id) }
        detachedWindows.retain(ids: Set(windowSurfaces.keys))
        reconnectSnapshot = nil
        reconnecting = false
        for id in reconnectMinimized { sendRemoteCommand(["command": "minimize", "window": id]) }
        reconnectMinimized.removeAll()
        for id in activeProxyWindows { sendRemoteCommand(["command": "restore", "window": id]) }
        for (id, app) in remoteWindows {
            if let desktop = desktopWindows[id] {
                desktop.setInputPaused(remoteInputPaused)
                desktop.setReconnecting(false)
            } else {
                proxies[app]?.proxy.channel.send(.init(kind: .inputPaused, id: id, paused: remoteInputPaused))
                proxies[app]?.proxy.channel.send(.init(kind: .reconnecting, id: id, paused: false))
            }
            if activeProxyWindows.contains(id), launchWatch.isWaiting(for: id) {
                watchFirstFrame(window: id, instance: windowSurfaces[id]?.instance?.value)
            }
        }
        for id in Array(pendingWindows.keys) { openPendingWindow(id) }
        if playAppAudio { sendRemoteCommand(["command": "audio", "enabled": true]) }
        requestCatalog()
    }

    private func removeRemoteWindow(_ id: UInt64) {
        mediaContext?.outgoingVideo.reset(id)
        pendingWindows.removeValue(forKey: id)
        windowLatencyThrottles.removeValue(forKey: id)
        deactivateProxy(id)
        if let desktop = desktopWindows.removeValue(forKey: id) {
            mediaContext?.setDesktop(id, active: false)
            desktop.didClose = nil
            desktop.requestClose = nil
            desktop.close()
            if desktopWindows.isEmpty {
                desktopCursorPollTask?.cancel()
                desktopCursorPollTask = nil
            }
        }
        guard let app = remoteWindows.removeValue(forKey: id) else { return }
        if app == RemoteApp.remoteDesktopID { return }
        if remoteWindows.values.contains(app) {
            proxies[app]?.proxy.channel.send(.init(kind: .close, id: id))
        } else {
            proxies.removeValue(forKey: app)?.proxy.stop()
        }
    }

    private func deactivateProxy(_ id: UInt64) {
        resizeRequests[id] = nil
        activeProxyWindows.remove(id)
        if activeProxyWindows.isEmpty { remoteInputPaused = false }
    }

    private func offerAppClose(message: String, instance: UInt64?, canQuit: Bool,
                               keepRunning: () -> Void) {
        guard !appClosePromptActive, !reconnecting, let host = connected else { return }
        let currentGeneration = generation
        appClosePromptActive = true
        defer { appClosePromptActive = false }
        let showQuit = canQuit && instance.map(dockInstances.canQuit) == true
        let alert = RemoteAppClose.alert(message: message, canQuit: showQuit)
        NSApp.activate()
        let response = alert.runModal()
        guard generation == currentGeneration, connected == host, !disconnecting, !reconnecting else { return }
        if response == .alertFirstButtonReturn {
            keepRunning()
        } else if showQuit, response == .alertSecondButtonReturn, let instance {
            requestAppQuit(instance)
        }
    }

    private func requestAppQuit(_ instance: UInt64, appID: String? = nil) {
        guard dockInstances.canQuit(instance) else { return }
        if let appID = appID ?? dockInstances.appID(for: instance) {
            pendingQuitApps[instance] = appID
        }
        StageDiagnostics.record(.client, .quitRequest)
        sendRemoteCommand(["command": "quit", "instance": instance])
    }

    private func detachProxy(_ id: UInt64) {
        guard remoteWindows[id] != nil || pendingWindows[id] != nil else { return }
        _ = launchWatch.end(window: id)
        if let surface = windowSurfaces[id] { detachedWindows.insert(surface) }
        removeRemoteWindow(id)
        if reconnecting { reconnectMinimized.insert(id) }
        sendRemoteCommand(["command": "minimize", "window": id])
    }

    private func proxyEvent(_ message: ProxyMessage, appID: String) {
        if message.kind == .quitApp {
            guard !reconnecting else {
                proxies.removeValue(forKey: appID)?.proxy.stop()
                return
            }
            dockBackgroundApps.remove(appID)
            let instance = dockInstances.quitTarget(for: appID)
                ?? windowSurfaces.values.first(where: { $0.app?.value == appID })?.instance?.value
            if let instance {
                pendingQuitApps[instance] = appID
                StageDiagnostics.record(.client, .quitRequest)
                if !sendRemoteCommand(["command": "quit", "instance": instance]) {
                    pendingQuitApps.removeValue(forKey: instance)
                    proxies.removeValue(forKey: appID)?.proxy.stop()
                }
            } else {
                proxies.removeValue(forKey: appID)?.proxy.stop()
            }
            return
        }
        if message.kind == .dropFiles, let drop = message.fileDrop {
            guard !reconnecting else { return }
            if message.id == 0 {
                guard remoteWindows.contains(where: {
                    $0.value == appID && !launchWatch.isWaiting(for: $0.key)
                }) else { return }
                if let app = activeApplications.first(where: { $0.id == appID }) {
                    for path in drop.paths {
                        openFile(URL(fileURLWithPath: path), with: app)
                    }
                }
            } else if remoteWindows[message.id] == appID, !launchWatch.isWaiting(for: message.id) {
                dropFiles(drop)
            }
            return
        }
        guard remoteWindows[message.id] == appID else { return }
        switch message.kind {
        case .videoQuality:
            guard let report = message.quality, !reconnecting, !disconnecting else { return }
            sendRemoteCommand(report.command(window: message.id))
        case .frameFlow:
            guard let flow = message.flow else { return }
            StageDiagnostics.buffer.append(.client, flow.dragSent == nil ? .videoFlow : .dragFlow,
                                           window: message.id, flow: flow)
        case .retryFrame:
            guard !reconnecting, launchWatch.isWaiting(for: message.id), activeProxyWindows.contains(message.id) else { return }
            watchFirstFrame(window: message.id, instance: windowSurfaces[message.id]?.instance?.value)
            sendRemoteCommand(["command": "resync", "window": message.id])
        case .resync:
            guard !reconnecting else { return }
            _ = sendRemoteCommand(["command": "resync", "window": message.id])
        case .requestResize:
            guard !reconnecting, !launchWatch.isWaiting(for: message.id),
                  remoteWindowResize, activeProxyWindows.contains(message.id),
                  let width = message.width, let height = message.height else { return }
            var command: [String: Any] = ["command": "resize_window", "window": message.id, "width": width, "height": height]
            if let requestID = message.resizeRequestID { command["request_id"] = requestID }
            if sendRemoteCommand(command) {
                resizeRequests[message.id] = message.resizeRequestID
            } else if let bounds = windowSurfaces[message.id]?.bounds {
                resizeRequests[message.id] = nil
                proxies[appID]?.proxy.channel.send(.init(kind: .resize, id: message.id, width: bounds.width, height: bounds.height,
                                                          resizeRequestID: message.resizeRequestID))
            }
        case .syncClipboard:
            if syncLocalClipboardIfNeeded(forceInitial: true) {
                clipboardSyncDelayUntil = ContinuousClock.now.advanced(by: .milliseconds(40))
            }
        case .input:
            guard !reconnecting, !launchWatch.isWaiting(for: message.id),
                  let input = message.input, input.window.value == message.id,
                  !input.event.requiresWindowContext || (remoteWindowContext && !remoteInputPaused) else { return }
            if let key = input.event.key, key.usage == 0x19, (input.modifiers & 8) != 0,
               let delayUntil = clipboardSyncDelayUntil, ContinuousClock.now < delayUntil {
                let remaining = ContinuousClock.now.duration(to: delayUntil)
                let currentGeneration = generation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: remaining)
                    guard let self, self.generation == currentGeneration, !self.reconnecting else { return }
                    self.sendInput(input)
                }
            } else {
                sendInput(input)
            }
        case .requestContext:
            guard !reconnecting, !launchWatch.isWaiting(for: message.id),
                  remoteWindowContext, activeProxyWindows.contains(message.id) else { return }
            var command: [String: Any] = ["command": "window_context", "window": message.id]
            if let request = message.requestID, UUID(uuidString: request) != nil { command["request_id"] = request }
            sendRemoteCommand(command)
        case .close:
            if appID == RemoteApp.remoteDesktopID {
                let instance = windowSurfaces[message.id]?.instance?.value
                    ?? dockInstances.quitTarget(for: appID)
                forgetRemoteWindow(message.id)
                if !reconnecting, let instance {
                    sendRemoteCommand(["command": "quit", "instance": instance])
                }
                return
            }
            if reconnecting || windowSurfaces[message.id]?.parent != nil {
                detachProxy(message.id)
                return
            }
            guard RemoteAppClose.shouldAsk(otherWindows: remoteWindows.contains(where: {
                $0.key != message.id && $0.value == appID && windowSurfaces[$0.key]?.parent == nil
            })) else {
                detachProxy(message.id)
                return
            }
            let surface = windowSurfaces[message.id]
            offerAppClose(message: String(localized: "Close the last remote window?"),
                          instance: surface?.instance?.value, canQuit: surface?.canQuit == true) {
                detachProxy(message.id)
            }
        case .minimize:
            deactivateProxy(message.id)
            if reconnecting { reconnectMinimized.insert(message.id) }
            sendRemoteCommand(["command": "minimize", "window": message.id])
        case .restore:
            activeProxyWindows.insert(message.id)
            reconnectMinimized.remove(message.id)
            proxies[appID]?.proxy.channel.send(.init(kind: .inputPaused, id: message.id, paused: remoteInputPaused))
            sendRemoteCommand(["command": "restore", "window": message.id])
            if !reconnecting, launchWatch.isWaiting(for: message.id) {
                watchFirstFrame(window: message.id, instance: windowSurfaces[message.id]?.instance?.value)
            }
        case .focus:
            guard !reconnecting else { return }
            activeProxyWindows.insert(message.id)
            sendRemoteCommand(["command": "focus", "window": message.id])
        default: break
        }
    }
    #endif

    private func closeRemoteWindows(preservingBackground: Bool = false) {
        mediaContext?.outgoingVideo.reset()
        stageLatency = nil
        summaryLatencyThrottle = LatencyThrottle()
        stopRemoteAudio()
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        firstWindowTransition = FirstWindowTransition()
        launchingProxyApps.removeAll()
        pendingQuitApps.removeAll()
        #endif
        remoteInputPaused = false
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        launchWatch = LaunchStageWatch()
        reconnectSnapshot = nil
        reconnectMinimized.removeAll()
        dockInstances = DockAppInstances()
        if !preservingBackground { dockBackgroundApps.removeAll() }
        pendingWindows.removeAll()
        windowSurfaces.removeAll()
        if !preservingBackground { detachedWindows = DetachedProxyWindows() }
        for id in remoteWindows.keys {
            StageDiagnostics.record(.client, .windowClosed, .session_ended, window: id)
        }
        remoteWindows.removeAll()
        windowLatencyThrottles.removeAll()
        resizeRequests.removeAll()
        activeProxyWindows.removeAll()
        desktopCursorPollTask?.cancel()
        desktopCursorPollTask = nil
        desktopPointerMoved = false
        let activeDesktops = desktopWindows
        desktopWindows.removeAll()
        mediaContext?.clearDesktops()
        for win in activeDesktops.values {
            win.didClose = nil
            win.requestClose = nil
            win.close()
        }
        let active = proxies
        proxies.removeAll()
        active.values.forEach { $0.proxy.stop() }
        #endif
    }

    private func stopRemoteAudio() {
        guard Self.experimentalRemoteWindows else { return }
        mediaContext?.audio.setEnabled(false)
        mediaContext?.mediaClock.reset()
    }

    func forget(_ device: RemoteDevice) {
        guard let handle, sra_revoke_peer(handle, device.id) == 0 else {
            error = CoreError.failed.localizedDescription
            return
        }
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        if interruptedApps.values.contains(where: { $0.peer == device.id }) { clearInterruptedWindows() }
        #endif
        automaticHosts.forget(device.id)
        hostModels.removeValue(forKey: device.id)
        wallpapers.removeValue(forKey: device.id)
        tailscaleAddresses.forget(device.id)
        directAddresses.removeValue(forKey: device.id)
        defaults.set(directAddresses, forKey: "crossNetworkDirectAddresses")
        resumableSessions.forget(device.id)
        approvedHostPeers.removeValue(forKey: device.id)
        if connected == device.id || connecting == device.id {
            disconnect(pauseAutomaticConnections: false)
        }
        pollTrust()
    }

    func hasManualRoute(to peer: String, allowsLocalNetwork: Bool = true) -> Bool {
        if cloudflareSignaling != nil { return true }
        if let saved = directAddresses[peer], NetworkAddresses.directEndpoint(saved) != nil,
           NetworkAddresses.numericEndpoint(saved) == nil {
            return true
        }
        let pairedPeer = paired.contains { $0.id == peer }
        return networkAddresses(for: peer, manual: true, trustedOnly: pairedPeer,
                                allowsLocalNetwork: allowsLocalNetwork).hasPath(relay: relay)
    }

    func canRefreshConnection(to peer: String, allowsLocalNetwork: Bool = true) -> Bool {
        guard let handle, role?.connects == true, !disconnecting, !reconnecting, refreshingPeer == nil,
              sra_peer_is_trusted_for(handle, peer, false) else { return false }
        if connected == peer { return true }
        return connected == nil && connecting == nil && catalogRequests[peer] == nil
            && hasManualRoute(to: peer, allowsLocalNetwork: allowsLocalNetwork)
    }

    func refreshConnection(to device: RemoteDevice, allowsLocalNetwork: Bool = true) {
        guard canRefreshConnection(to: device.id, allowsLocalNetwork: allowsLocalNetwork) else { return }
        refreshTailscalePresence()
        refreshCloudflarePresence()
        if connected == device.id {
            requestCatalog()
        } else if presenceRefresh != nil || cloudflarePresenceTask != nil {
            let tailscaleTask = presenceRefresh
            let cloudflareTask = cloudflarePresenceTask
            let generation = self.generation
            refreshingPeer = device.id
            Task { [weak self] in
                await tailscaleTask?.value
                await cloudflareTask?.value
                guard let self, self.generation == generation else { return }
                self.refreshingPeer = nil
                guard self.connected == nil,
                      self.canRefreshConnection(to: device.id, allowsLocalNetwork: allowsLocalNetwork) else { return }
                self.connect(device, manual: true, requirePaired: true, allowsLocalNetwork: allowsLocalNetwork)
            }
        } else {
            connect(device, manual: true, requirePaired: true, allowsLocalNetwork: allowsLocalNetwork)
        }
    }

    enum RefreshAction: Equatable {
        case retry(allowsLocalNetwork: Bool)
        case checkLocalNetwork
    }

    func refreshAction(for peer: String, network: Permissions.NetworkStatus) -> RefreshAction? {
        let allowsLocalNetwork = network != .blocked
        guard canRefreshConnection(to: peer, allowsLocalNetwork: allowsLocalNetwork) else { return nil }
        if network == .unverified || canRefreshConnection(to: peer, allowsLocalNetwork: false) {
            return .retry(allowsLocalNetwork: allowsLocalNetwork)
        }
        return .checkLocalNetwork
    }

    func refreshConnection(to device: RemoteDevice, network: Permissions.NetworkStatus,
                           checkLocalNetwork: (@escaping (Permissions.NetworkStatus) -> Void) -> Void) {
        switch refreshAction(for: device.id, network: network) {
        case .retry(let allowsLocalNetwork):
            refreshConnection(to: device, allowsLocalNetwork: allowsLocalNetwork)
        case .checkLocalNetwork:
            checkLocalNetwork { [weak self] result in
                guard let self, self.canRefreshConnection(to: device.id) else { return }
                switch result {
                case .unverified:
                    self.refreshConnection(to: device)
                case .blocked:
                    self.error = String(localized: "Local Network access is off. Allow SRA in System Settings › Privacy & Security › Local Network, then refresh the connection again.")
                case .unavailable:
                    self.error = CoreError.failed.localizedDescription
                case .unchecked, .checking:
                    break
                }
            }
        case nil:
            break
        }
    }

    func canPairAgain(to peer: String, directAddress: String?) -> Bool {
        guard let handle, role?.connects == true, peer != deviceID, connected == nil, connecting == nil,
              !disconnecting, !reconnecting, catalogRequests[peer] == nil,
              sra_peer_is_trusted_for(handle, peer, false) else { return false }
        let normalizedDirect = directAddress.flatMap(NetworkAddresses.directEndpoint)
        if normalizedDirect != nil || cloudflareSignaling != nil { return true }
        let routes = networkAddresses(for: peer, manual: true, trustedOnly: true, directAddress: nil,
                                      reauthorize: true)
        return routes.hasPath(relay: relay)
    }

    func pairAgain(to device: RemoteDevice, directAddress: String? = nil) {
        guard canPairAgain(to: device.id, directAddress: directAddress) else { return }
        connect(device, manual: true, directAddress: directAddress, reauthorize: true)
    }

    private func networkAddresses(for peer: String, manual: Bool, trustedOnly: Bool,
                                  directAddress: String? = nil, resolvedDirect: [String]? = nil,
                                  resolvedSignaledDirect: [String] = [],
                                  tailscaleAvailable: Bool? = nil,
                                  reauthorize: Bool = false, allowsLocalNetwork: Bool = true) -> NetworkAddresses {
        let rawDirect = directAddress ?? directAddresses[peer]
        var directList: [String]
        if let resolvedDirect {
            directList = resolvedDirect
        } else if let rawDirect, let numeric = NetworkAddresses.numericEndpoint(rawDirect) {
            directList = [numeric]
        } else {
            directList = []
        }
        var signaledList = resolvedSignaledDirect
        if let cfDirect = cloudflarePresenceHosts[peer]?.directEndpoints {
            for ep in cfDirect where !signaledList.contains(ep) {
                signaledList.append(ep)
            }
        }
        let hasTailscale = { tailscaleAvailable ?? (self.localTailscaleIPv4() != nil) }
        let tailscale = hasTailscale()
            ? tailscaleAddresses.candidates(for: peer, discovery: presenceHosts[peer], trusted: trustedOnly)
            : (saved: nil, discovered: nil)
        let remembered = trustedOnly && (directAddress == nil || reauthorize)
            ? lastEndpoints[peer].flatMap { Tailscale.endpoint($0) == nil || hasTailscale() ? $0 : nil }
            : nil
        if reauthorize, directAddress != nil {
            let fallback = remembered.map { directList.contains($0) ? [] : [$0] } ?? []
            return NetworkAddresses(lan: addresses[peer], direct: directList + fallback,
                                    signaledDirect: signaledList,
                                    tailscale: tailscale.saved, discoveredTailscale: tailscale.discovered,
                                    allowsFallback: manual, allowsLocalNetwork: allowsLocalNetwork)
        }
        return NetworkAddresses(lan: addresses[peer], direct: directList,
                                signaledDirect: signaledList,
                                tailscale: tailscale.saved, discoveredTailscale: tailscale.discovered,
                                allowsFallback: manual, remembered: remembered,
                                allowsLocalNetwork: allowsLocalNetwork)
    }

    private func connect(_ device: RemoteDevice, manual: Bool, directAddress: String? = nil,
                         tailscaleAvailable: Bool? = nil, requirePaired: Bool = false, reauthorize: Bool = false,
                         allowsLocalNetwork: Bool = true) {
        let candidateDirect = manual ? (directAddress ?? directAddresses[device.id]) : directAddress
        let normalizedHostname: String?
        if let candidateDirect, NetworkAddresses.numericEndpoint(candidateDirect) == nil {
            normalizedHostname = NetworkAddresses.directEndpoint(candidateDirect)
        } else {
            normalizedHostname = nil
        }
        let signalingConfig = (addresses[device.id] == nil) ? cloudflareSignaling : nil
        let signalingIdentity = (signalingConfig != nil) ? trust.flatMap { SignalingIdentity(seed: $0.seed) } : nil
        if (normalizedHostname != nil || (signalingConfig != nil && signalingIdentity != nil)),
           handle != nil, role?.connects == true, device.id != deviceID,
           connecting == nil, connected == nil, !disconnecting, catalogRequests[device.id] == nil {
            let gen = generation
            let numericDirect = candidateDirect.flatMap(NetworkAddresses.numericEndpoint)
            connecting = device.id
            connectStarted = .now
            resolveTask?.cancel()
            closeSignalingBridges(includeActive: false)
            resolveTask = Task { [weak self] in
                async let dnsResolved: [String] = {
                    if let normalizedHostname {
                        return await NetworkAddresses.resolveDirectEndpoints(normalizedHostname)
                    }
                    return numericDirect.map { [$0] } ?? []
                }()
                async let holePunch: CloudflareClientSignaling.NegotiationResult? = {
                    if let signalingConfig, let signalingIdentity {
                        return await CloudflareClientSignaling.negotiateHolePunch(
                            config: signalingConfig,
                            identity: signalingIdentity,
                            hostID: device.id
                        )
                    }
                    return nil
                }()
                let (resolvedDNS, punched) = await (dnsResolved, holePunch)
                await MainActor.run {
                    guard let self, self.generation == gen, self.resolveTask != nil,
                          !Task.isCancelled else {
                        punched?.bridge?.close()
                        return
                    }
                    self.resolveTask = nil
                    self.connecting = nil
                    self.connectStarted = nil
                    self.pendingSignalingBridge?.close()
                    self.pendingSignalingBridge = punched?.bridge

                    var signaledMerged: [String] = []
                    if let bridgeEndpoint = punched?.bridge?.localEndpoint {
                        signaledMerged.append(bridgeEndpoint)
                    }
                    for directEP in punched?.directEndpoints ?? [] where !signaledMerged.contains(directEP) {
                        signaledMerged.append(directEP)
                    }

                    if signaledMerged.isEmpty, resolvedDNS.isEmpty,
                       normalizedHostname != nil, directAddress != nil, manual,
                       signalingConfig == nil {
                        self.error = String(localized: "Could not resolve the direct host address.")
                        return
                    }
                    let effectiveDirectArg = normalizedHostname != nil
                        ? directAddress.map { _ in normalizedHostname! }
                        : directAddress
                    self.startClientConnection(device, manual: manual, directAddress: effectiveDirectArg,
                                               resolvedDirect: resolvedDNS.isEmpty ? nil : Array(resolvedDNS.prefix(4)),
                                               resolvedSignaledDirect: Array(signaledMerged.prefix(4)),
                                               tailscaleAvailable: tailscaleAvailable,
                                               requirePaired: requirePaired, reauthorize: reauthorize,
                                               allowsLocalNetwork: allowsLocalNetwork)
                }
            }
            return
        }
        startClientConnection(device, manual: manual, directAddress: directAddress, resolvedDirect: nil,
                              resolvedSignaledDirect: [],
                              tailscaleAvailable: tailscaleAvailable, requirePaired: requirePaired,
                              reauthorize: reauthorize, allowsLocalNetwork: allowsLocalNetwork)
    }

    private func startClientConnection(_ device: RemoteDevice, manual: Bool, directAddress: String?,
                                       resolvedDirect: [String]?, resolvedSignaledDirect: [String],
                                       tailscaleAvailable: Bool?,
                                       requirePaired: Bool, reauthorize: Bool, allowsLocalNetwork: Bool) {
        let pairedHost = paired.contains { $0.id == device.id }
        let trustedOnly = requirePaired || !manual || (pairedHost && !reauthorize)
        let routes = networkAddresses(for: device.id, manual: manual, trustedOnly: trustedOnly || pairedHost,
                                      directAddress: directAddress, resolvedDirect: resolvedDirect,
                                      resolvedSignaledDirect: resolvedSignaledDirect,
                                      tailscaleAvailable: tailscaleAvailable,
                                      reauthorize: reauthorize, allowsLocalNetwork: allowsLocalNetwork)
        guard let handle, role?.connects == true, device.id != deviceID,
              routes.hasPath(relay: relay), let json = routes.json,
              connecting == nil, connected == nil, !disconnecting, catalogRequests[device.id] == nil else {
            closeSignalingBridges(includeActive: false)
            if !manual && pairedHost {
                automaticHosts.triedTailscale(device.id)
            }
            if manual {
                StageDiagnostics.record(.client, .connectRejected, .blocked)
                error = CoreError.failed.localizedDescription
            }
            return
        }
        let session = trustedOnly ? resumableSessions.session(for: device.id) : nil
        let automaticRemembered = !manual && (routes.tailscale != nil || routes.discoveredTailscale != nil || !routes.direct.isEmpty)
        let result = sra_start_client_network_resume(handle, device.id, json, trustedOnly, session)
        StageDiagnostics.record(.client, .connectAttempt, manual ? .manual : .automatic, code: Int(result))
        if result == 0 {
            connecting = device.id
            connectStarted = .now
            automaticTailscaleAttempt = automaticRemembered ? device.id : nil
            if automaticHosts.enabled { lastDisconnectedHost = nil }
            manualConnection = manual
            allowsPairing = !trustedOnly
            let resolvedSet = Set((resolvedDirect ?? []).filter { $0 != pendingSignalingBridge?.localEndpoint })
            pendingDirectAddress = directAddress.map { ($0, routes.lan, reauthorize && routes.direct.count > 1, resolvedSet) }
            names[device.id] = device.name
            defaults.set(names, forKey: "pairedDeviceNames")
        } else {
            closeSignalingBridges(includeActive: false)
            if result == SRA_ERR_NOT_PAIRED {
                automaticHosts.forget(device.id)
                wallpapers.removeValue(forKey: device.id)
                tailscaleAddresses.forget(device.id)
            } else if automaticRemembered {
                automaticHosts.triedTailscale(device.id)
            }
            if manual {
                error = result == SRA_ERR_NOT_PAIRED
                    ? String(localized: "This Mac is no longer paired. Forget it in Settings, then pair again.")
                    : CoreError.failed.localizedDescription
            }
        }
    }

    private func startPresenceMonitor() {
        stopPresenceMonitor()
        guard hostPort != nil else { return }
        syncTailscalePresenceResponder()
        let monitor = NWPathMonitor()
        presenceMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] _ in
            DispatchQueue.main.async {
                guard let self, let monitor, self.presenceMonitor === monitor else { return }
                self.syncTailscalePresenceResponder()
            }
        }
        monitor.start(queue: .global(qos: .utility))
        // A utun address or occupied discovery port can change without a default path change.
        presenceFallback = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15), tolerance: .seconds(2)) }
                catch { return }
                guard let self, !Task.isCancelled, self.hostPort != nil else { return }
                self.syncTailscalePresenceResponder()
            }
        }
    }

    private func stopPresenceMonitor() {
        presenceMonitor?.cancel()
        presenceMonitor = nil
        presenceFallback?.cancel()
        presenceFallback = nil
        presenceSharing.stop()
    }

    private func syncTailscalePresenceResponder() {
        let id = deviceID
        let name = self.name
        presenceSharing.sync(localIP: localTailscaleIPv4(), hostPort: hostPort) { ip, port in
            guard let id else { return nil }
            return TailscalePresenceResponder(localIP: ip, id: id, name: name, quicPort: port)
        }
    }

    private func publishDiscoveredHosts() {
        let withTailscale = lanDevices.merging(presenceHosts.mapValues { RemoteDevice(id: $0.id, name: $0.name) }) {
            lan, _ in lan
        }
        let discovered = withTailscale.merging(
            cloudflarePresenceHosts.mapValues {
                RemoteDevice(id: $0.hostID, name: $0.name.isEmpty ? displayName($0.hostID) : $0.name)
            }
        ) { existing, _ in existing }
        if Set(devices.map(\.id)) != Set(discovered.keys) {
            StageDiagnostics.record(.client, .discovered, count: discovered.count)
        }
        devices = discovered.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func refreshCloudflarePresence() {
        guard cloudflarePresenceTask == nil else { return }
        guard let config = cloudflareSignaling, role?.connects == true,
              let seed = trust?.seed, let identity = SignalingIdentity(seed: seed) else {
            if !cloudflarePresenceHosts.isEmpty {
                cloudflarePresenceHosts = [:]
                publishDiscoveredHosts()
            }
            return
        }
        let fallbackTargets = paired.map(\.id)
        let ownID = deviceID
        let currentGeneration = generation
        cloudflarePresenceTask = Task { [weak self] in
            let online = await CloudflareClientSignaling.discoverOnlineHosts(
                config: config,
                identity: identity,
                fallbackHostIDs: fallbackTargets,
                ownDeviceID: ownID
            )
            await MainActor.run {
                guard let self, self.generation == currentGeneration else { return }
                self.cloudflarePresenceTask = nil
                guard self.cloudflareSignaling == config else { return }
                var namesChanged = false
                for item in online.values where !item.name.isEmpty && self.names[item.hostID] != item.name {
                    self.names[item.hostID] = item.name
                    namesChanged = true
                }
                if namesChanged {
                    self.defaults.set(self.names, forKey: "pairedDeviceNames")
                }
                if self.cloudflarePresenceHosts != online {
                    self.cloudflarePresenceHosts = online
                    self.publishDiscoveredHosts()
                    if self.connected != nil {
                        self.requestCatalog()
                    } else {
                        self.connectAutomatically(tailscaleAvailable: self.localTailscaleIPv4() != nil)
                    }
                }
            }
        }
    }

    private func refreshTailscalePresence() {
        guard presenceRefresh == nil else { return }
        guard let ownID = deviceID, let ip = localTailscaleIPv4(), Tailscale.isIPv4(ip) else {
            applyTailscalePresence([:])
            return
        }
        let generation = self.generation
        let client = presenceClient
        presenceRefresh = Task { [weak self] in
            let hosts = await client.discover(localIP: ip, ownID: ownID)
            guard let self, self.generation == generation else { return }
            self.presenceRefresh = nil
            var discovered: [String: TailscaleDiscoveredHost] = [:]
            if self.localTailscaleIPv4() == ip {
                for host in hosts.sorted(by: { $0.endpoint < $1.endpoint }) where discovered[host.id] == nil {
                    discovered[host.id] = host
                }
            }
            self.applyTailscalePresence(discovered)
            self.publishDiscoveredHosts()
        }
    }

    private func applyTailscalePresence(_ discovered: [String: TailscaleDiscoveredHost]) {
        if let peer = connected ?? connecting, let handle {
            if let endpoint = discovered[peer]?.endpoint {
                _ = sra_update_client_tailscale(handle, peer, endpoint)
            } else {
                _ = sra_update_client_tailscale(handle, peer, nil)
            }
        }
        presenceHosts = discovered
    }

    private func connectAutomatically(tailscaleAvailable: Bool) {
        guard connected == nil, connecting == nil, !disconnecting, refreshingPeer == nil else { return }
        let nearby = devices.filter { catalogRequests[$0.id] == nil }
        let nearbyIDs = Set(nearby.map(\.id))
        let remembered = paired.filter {
            !nearbyIDs.contains($0.id) && catalogRequests[$0.id] == nil
                && networkAddresses(for: $0.id, manual: false, trustedOnly: true,
                                    tailscaleAvailable: tailscaleAvailable).hasPath(relay: nil)
        }
        if let known = automaticHosts.nextHost(in: nearby, trusted: (trust?.trustedIDs(for: .outbound) ?? []).subtracting(incompatibleHosts),
                                               remembered: remembered,
                                               preferred: lastDisconnectedHost.flatMap {
                                                   let knownEndpoint = lastEndpoints[$0] != nil
                                                       || cloudflarePresenceHosts[$0] != nil
                                                       || (tailscaleAvailable && tailscaleAddresses.endpoints[$0] != nil)
                                                   return knownEndpoint ? $0 : nil
                                               }) {
            connect(known, manual: false, tailscaleAvailable: tailscaleAvailable)
        }
    }

    private func event(_ envelope: [String: Any], generation: UUID) {
        guard generation == self.generation, let handle,
              let kind = envelope["event"] as? String else { return }
        let payload = envelope["data"] as? [String: Any] ?? [:]
        if let hostGeneration = (payload["host_generation"] as? NSNumber)?.uint64Value,
           hostGeneration != 0, hostGeneration != sra_host_generation(handle) { return }
        switch kind {
        case "video_recovery":
            StageDiagnostics.record(.client, .datagramFrames, count: (payload["frames"] as? NSNumber)?.intValue)
            StageDiagnostics.record(.client, .recoveredShards, count: (payload["recovered"] as? NSNumber)?.intValue)
            StageDiagnostics.record(.client, .videoResyncs, count: (payload["resyncs"] as? NSNumber)?.intValue)
            for (field, event) in [("delayed", StageDiagnostics.Event.delayedFrames),
                                   ("partial_timeouts", .partialTimeouts), ("retries", .refreshRetries)] {
                if let count = payload[field] as? Int, count > 0 {
                    StageDiagnostics.record(.client, event, count: count)
                }
            }
        case "audio_flow":
            if let owner = mediaContext {
                let state = owner.mediaClock.report()
                owner.audio.report(AudioFlow(payload, bufferMs: state.bufferMs, lateVideo: state.late))
            }
        case "shared_drive":
            guard let connected, !disconnecting else { return }
            sharedDrive.update(payload["url"] as? String, name: displayName(connected))
        case "host_started":
            StageDiagnostics.record(.host, .hostStarted)
            hosting = true
            hostPort = (payload["port"] as? NSNumber)?.uint16Value
            if let hostPort { defaults.set(Int(hostPort), forKey: "lastHostUDPPort") }
            startPresenceMonitor()
            syncRouterPortMapper()
            syncHostSignalingDaemon()
        case "host_peer":
            guard let peer = payload["peer"] as? String, let connected = payload["connected"] as? Bool else { return }
            StageDiagnostics.record(.host, connected ? .peerConnected : .peerDisconnected)
            hostPeers.removeAll { $0.id == peer }
            if connected { hostPeers.append(RemoteDevice(id: peer, name: displayName(peer))) }
            hostBackend?.setHostPeers(Set(hostPeers.map(\.id)))
        case "host_connection_error":
            if payload["reason"] as? String == "protocol_mismatch" {
                error = String(localized: "Incompatible versions. Update SRA on both Macs.")
            }
            let phase = (payload["phase"] as? String).flatMap(StageDiagnostics.ConnectionPhase.init(rawValue:))
            StageDiagnostics.record(.host, .hostConnectionError, .init(sanitizing: payload["reason"] as? String),
                                    phase: phase)
        case "discovered":
            guard let id = payload["device"] as? String, let name = payload["name"] as? String,
                  let address = payload["address"] as? String, !address.contains("[") else { return }
            found[id] = (RemoteDevice(id: id, name: name), address)
        case "discovery_ended":
            lanDevices = found.mapValues(\.0)
            addresses = found.mapValues(\.1)
            found = [:]
            refreshTailscalePresence()
            refreshCloudflarePresence()
            publishDiscoveredHosts()
            for peer in library.availablePeers where addresses[peer] == nil && peer != connected {
                library.markUnavailable(peer)
                catalogRefresh.removeValue(forKey: peer)
            }
            requestCatalog()
            Task { [weak self, refresh = presenceRefresh, cfRefresh = cloudflarePresenceTask] in
                await refresh?.value
                await cfRefresh?.value
                guard let self, self.generation == generation else { return }
                self.connectAutomatically(tailscaleAvailable: refresh != nil && self.localTailscaleIPv4() != nil)
                self.refreshLibrary()
                try? await Task.sleep(for: .seconds(1))
                guard self.generation == generation, let handle = self.handle else { return }
                _ = sra_discover(handle, 1_500)
            }
        case "pairing":
            guard let peer = payload["peer"] as? String, let code = payload["code"] as? String,
                  let role = payload["role"] as? String else { return }
            let id: PairingPrompt.ID
            switch role {
            case "host":
                guard let token = (payload["token"] as? NSNumber)?.uint64Value else { return }
                StageDiagnostics.record(.host, .pairingRequested)
                guard promptQueue.count < 3 else {
                    _ = sra_pair_approve(handle, token, false)
                    StageDiagnostics.record(.host, .pairingDecision, .blocked)
                    return
                }
                id = .host(token)
            case "client":
                guard allowsPairing, !disconnecting, connecting == peer else { return }
                StageDiagnostics.record(.client, .pairingRequested)
                id = .client
            default:
                return
            }
            let request = PairingPrompt(id: id, peer: peer, device: displayName(peer), code: code,
                                        deadline: .now.advanced(by: PairingPrompt.lifetime))
            if prompt == nil { prompt = request } else { promptQueue.append(request) }
            if request.host { schedulePairingExpiry() }
        case "pairing_closed":
            guard let token = (payload["token"] as? NSNumber)?.uint64Value else { return }
            clearPairingPrompt(.host(token))
        case "connected":
            let resumed = payload["resumed"] as? Bool == true
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            let requested = retryApp
            clearInterruptedWindows()
            if !resumed, requested?.peer == connecting { retryApp = requested }
            let capabilities = (payload["capabilities"] as? [String: Any])?["capabilities"] as? [Int]
            remoteWindowContext = capabilities?.contains(10) == true
            remoteWindowResize = capabilities?.contains(11) == true
            if reconnecting, Self.experimentalRemoteWindows {
                if !resumed { closeRemoteWindows(preservingBackground: true) }
                reconnectSnapshot = ReconnectWindowSnapshot(missing: Set(windowSurfaces.keys))
            }
            #endif
            connected = connecting ?? connected
            let endpoint = payload["endpoint"] as? String
            var route = (payload["path"] as? String).flatMap(ConnectionRoute.init(rawValue:))
            if let pendingBridge = pendingSignalingBridge {
                if endpoint == pendingBridge.localEndpoint {
                    activeSignalingBridge?.close()
                    activeSignalingBridge = pendingBridge
                    pendingSignalingBridge = nil
                    holePunchPeerEndpoint = pendingBridge.remoteEndpoint
                    route = .holePunch
                } else {
                    pendingBridge.close()
                    pendingSignalingBridge = nil
                    if let activeBridge = activeSignalingBridge, endpoint == activeBridge.localEndpoint {
                        holePunchPeerEndpoint = activeBridge.remoteEndpoint
                        route = .holePunch
                    } else {
                        activeSignalingBridge?.close()
                        activeSignalingBridge = nil
                        holePunchPeerEndpoint = nil
                    }
                }
            } else if let activeBridge = activeSignalingBridge, endpoint == activeBridge.localEndpoint {
                holePunchPeerEndpoint = activeBridge.remoteEndpoint
                route = .holePunch
            } else {
                activeSignalingBridge?.close()
                activeSignalingBridge = nil
                holePunchPeerEndpoint = nil
            }
            StageDiagnostics.record(.client, .connected, .init(sanitizing: route?.rawValue),
                                    count: payload["reconnect_attempts"] as? Int, elapsedMs: payload["elapsed_ms"] as? Int)
            StageDiagnostics.record(.client, .handshake, resumed ? .resumed : .fresh)
            connectionRoute = route
            if route == .tailscale,
               let endpoint,
               let ip = endpoint.split(separator: ":").first.map(String.init),
               Tailscale.isIPv4(ip) {
                probeTailscalePath(peerIP: ip)
            } else {
                clearTailscaleProbe()
            }
            if let connected {
                if route?.remembersEndpoint == true {
                    rememberEndpoint(payload, for: connected)
                }
                if route == .tailscale, payload["peer"] as? String == connected,
                   sra_peer_is_trusted_for(handle, connected, false) {
                    tailscaleAddresses.record(endpoint, for: connected, trusted: true)
                }
                incompatibleHosts.remove(connected)
                automaticHosts.manualHosts.remove(connected)
                resumableSessions.record(payload["session"] as? String, for: connected)
                if let pending = pendingDirectAddress {
                    let endpointMatches = !pending.requiresEndpointMatch
                        || endpoint == pending.address
                        || (endpoint.map { pending.resolved.contains($0) } ?? false)
                    if endpointMatches,
                       let confirmedAddress = ConnectionRoute.confirmedDirectAddress(pending.address, lan: pending.lan,
                                                                                    via: route, tailscale: endpoint) {
                        directAddresses[connected] = confirmedAddress
                        defaults.set(directAddresses, forKey: "crossNetworkDirectAddresses")
                    }
                }
            }
            if manualConnection && !disconnecting {
                automaticHosts.enabled = true
                lastDisconnectedHost = nil
            }
            resetConnectionAttempt(keepReconnecting: reconnecting && Self.experimentalRemoteWindows)
            pollTrust()
            if Self.experimentalRemoteWindows, playAppAudio {
                mediaContext?.audio.setEnabled(true)
                sendRemoteCommand(["command": "audio", "enabled": true])
            }
            if Self.experimentalRemoteWindows {
                sendClientDisplayMetrics()
            }
            requestCatalog()
        case "catalog":
            guard let peer = payload["peer"] as? String,
                  let device = catalogRequests.removeValue(forKey: peer),
                  sra_peer_is_trusted_for(handle, peer, false) else { return }
            if let list = payload["list"] as? [String: Any], let apps = RemoteApp.catalog(from: list, device: device) {
                rememberEndpoint(payload, for: device.id)
                guard addresses[peer] != nil, allowsCatalog(for: peer) else {
                    library.markUnavailable(peer)
                    return
                }
                tailscaleAddresses.record(list["tailscale_address"] as? String, for: peer, trusted: true)
                var updated = library
                updated.replace(apps, for: peer)
                if updated != library { library = updated }
            } else {
                library.markUnavailable(peer)
                if payload["code"] as? Int32 == SRA_ERR_NOT_PAIRED {
                    automaticHosts.forget(peer)
                    tailscaleAddresses.forget(peer)
                    library.retainPaired((trust?.trustedIDs(for: .outbound) ?? []).subtracting([peer]))
                }
            }
        case "latency":
            guard connected != nil, !disconnecting,
                  let id = payload["window"] as? UInt64,
                  let rtt = payload["rtt_us"] as? UInt32 else { return }
            let latency = StageLatency(captureUs: payload["capture_us"] as? UInt32,
                                       encodeUs: payload["encode_us"] as? UInt32, rttUs: rtt,
                                       decodeUs: payload["decode_us"] as? UInt32,
                                       sendQueueUs: payload["send_queue_us"] as? UInt32)
            let now = ContinuousClock.now
            if stageLatency != latency, summaryLatencyThrottle.allowsUpdate(at: now) {
                stageLatency = latency
            }
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            if let app = remoteWindows[id] {
                if windowLatencyThrottles[id, default: LatencyThrottle()].allowsUpdate(at: now) {
                    if let desktop = desktopWindows[id] {
                        var sample = latency
                        if sample.decodeUs == nil { sample.clientQueueUs = desktop.videoQueueUs }
                        desktop.updateLatency(sample)
                    } else {
                        proxies[app]?.proxy.channel.send(.init(kind: .latency, id: id, latency: latency))
                    }
                }
            } else {
                pendingWindows[id]?.latency = latency
            }
            #endif
        case "clipboard":
            if let text = envelope["data"] as? String {
                applyRemoteClipboard(text)
            }
        case "protocol":
            if connected != nil { applyFileEvent(payload) }
            if Self.experimentalRemoteWindows, connected != nil { applyWindowEvent(payload) }
            if let id = connected, !disconnecting, sra_peer_is_trusted_for(handle, id, false),
               let list = payload["AppList"] as? [String: Any],
               let catalog = RemoteApp.catalog(from: list, device: RemoteDevice(id: id, name: displayName(id))) {
                hostModels[id] = MacDeviceModel.validated(list["host_model"] as? String)
                acceptWallpaper(list["wallpaper_rgba"], peer: id, hasApps: !catalog.isEmpty)
                tailscaleAddresses.record(list["tailscale_address"] as? String, for: id, trusted: true)
                if catalog != activeApplications || !library.availablePeers.contains(id) {
                    activeApplications = catalog
                    library.replace(catalog, for: id)
                    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
                    for id in Array(pendingWindows.keys) { openPendingWindow(id) }
                    if let request = retryApp, request.peer == id {
                        retryApp = nil
                        if let app = catalog.first(where: { $0.id == request.appID }) { launch(app) }
                    }
                    #endif
                }
            }
        case "reconnecting":
            StageDiagnostics.record(.client, .reconnecting, .init(sanitizing: payload["reason"] as? String))
            stageLatency = nil
            summaryLatencyThrottle = LatencyThrottle()
            stopRemoteAudio()
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            launchingProxyApps.removeAll()
            pendingQuitApps.removeAll()
            #endif
            remoteInputPaused = false
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            reconnectSnapshot = nil
            resizeRequests.removeAll()
            dockInstances.invalidate()
            launchWatch.keepFrameWaits(for: Set(remoteWindows.keys))
            if error == String(localized: "A window was found, but no picture has arrived yet.") {
                error = nil
            }
            pendingWindows.removeAll()
            windowLatencyThrottles.removeAll()
            for (id, app) in remoteWindows {
                if let desktop = desktopWindows[id] {
                    desktop.setReconnecting(true)
                } else {
                    proxies[app]?.proxy.channel.send(.init(kind: .reconnecting, id: id, paused: true))
                }
            }
            #endif
            if let connected { library.markUnavailable(connected) }
            activeApplications = []
            filesAllowed = false
            setClipboardAllowed(false)
            fileTransferStatus = nil
            connecting = connected
            connected = nil
            connectionRoute = nil
            clearTailscaleProbe()
            closeSignalingBridges(includeActive: false)
            reconnecting = true
            refreshTailscalePresence()
            refreshCloudflarePresence()
        case "reconnect_attempt":
            StageDiagnostics.record(.client, .reconnectAttempt, count: payload["count"] as? Int)
        case "disconnected":
            sharedDrive.stop()
            StageDiagnostics.record(.client, .disconnected,
                                    disconnecting ? .manual : .init(sanitizing: payload["reason"] as? String),
                                    count: payload["count"] as? Int, elapsedMs: payload["elapsed_ms"] as? Int)
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            retryApp = nil
            if !disconnecting, payload["reason"] as? String != "unpaired",
               let peer = connected ?? (reconnecting ? connecting : nil) {
                preserveInterruptedWindows(peer: peer)
            }
            #endif
            finishFailedTailscaleAttempt()
            closeRemoteWindows()
            filesAllowed = false
            setClipboardAllowed(false)
            fileTransferStatus = nil
            lastDisconnectedHost = connecting ?? connected
            if let lastDisconnectedHost { library.markUnavailable(lastDisconnectedHost) }
            activeApplications = []
            disconnecting = false
            connected = nil
            connectionRoute = nil
            clearTailscaleProbe()
            closeSignalingBridges()
            resetConnectionAttempt()
        case "error":
            let code = payload["code"] as? Int32
            let notPaired = code == SRA_ERR_NOT_PAIRED
            let hostBusy = code == SRA_ERR_HOST_BUSY
            let result: StageDiagnostics.Detail
            if let reason = envelope["reason"] as? String {
                result = .init(sanitizing: reason)
            } else {
                switch code {
                case SRA_ERR_NOT_PAIRED: result = .unpaired
                case SRA_ERR_HOST_BUSY: result = .busy
                case SRA_ERR_PAIRING_DECLINED: result = .declined
                case SRA_ERR_PAIRING_EXPIRED: result = .expired
                case SRA_ERR_PAIRING_INCOMPATIBLE: result = .unavailable
                default: result = .failed
                }
            }
            if let start = connectStarted, connecting != nil {
                let elapsed = start.duration(to: .now).components
                StageDiagnostics.record(.client, .connectionError, result,
                                        elapsedMs: Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
            }
            if notPaired,
               let peer = connecting ?? lastDisconnectedHost {
                automaticHosts.forget(peer)
                tailscaleAddresses.forget(peer)
                library.retainPaired((trust?.trustedIDs(for: .outbound) ?? []).subtracting([peer]))
            } else {
                finishFailedTailscaleAttempt()
            }
            var showAlert = manualConnection && !disconnecting
            #if DEBUG || SRA_EXPERIMENTAL_TRIAL
            if let retry = retryApp, retry.peer == connecting {
                if notPaired { clearInterruptedWindows() }
                else if !hostBusy, result == .transport || result == .timeout || result == .failed {
                    showAlert = false
                }
            }
            #endif
            if result == .protocol_mismatch {
                if let peer = connecting ?? lastDisconnectedHost { incompatibleHosts.insert(peer) }
                error = String(localized: "Incompatible versions. Update SRA on both Macs.")
            } else if showAlert {
                if notPaired {
                    error = String(localized: "The remote Mac requires pairing approval. Choose Pair Again to request it.")
                } else if hostBusy {
                    error = String(localized: "The Host is already sharing with another client. Try again after it disconnects.")
                } else if code == SRA_ERR_PAIRING_DECLINED {
                    error = String(localized: "The remote Mac declined pairing.")
                } else if code == SRA_ERR_PAIRING_EXPIRED {
                    showPairingExpired()
                } else if code == SRA_ERR_PAIRING_INCOMPATIBLE {
                    error = String(localized: "Update both Macs before pairing.")
                } else if result == .transport || result == .timeout || result == .failed {
                    error = String(localized: "Cannot reach the remote Mac. Check its network and sharing settings.")
                } else {
                    error = envelope["data"] as? String ?? CoreError.failed.localizedDescription
                }
            }
            disconnecting = false
            closeSignalingBridges(includeActive: false)
            resetConnectionAttempt()
        default:
            break
        }
    }

    private func finishFailedTailscaleAttempt() {
        if let peer = automaticTailscaleAttempt, !disconnecting {
            automaticHosts.triedTailscale(peer)
        }
    }

    private func resetConnectionAttempt(keepReconnecting: Bool = false) {
        clearPairingPrompt(.client)
        connecting = nil
        connectStarted = nil
        if !keepReconnecting { reconnecting = false }
        manualConnection = false
        allowsPairing = false
        pendingDirectAddress = nil
        automaticTailscaleAttempt = nil
    }

    func displayName(_ id: String) -> String {
        names[id] ?? String(localized: "Mac · \(String(id.prefix(8)))")
    }

    private func pollTrust() {
        guard let snapshot = trust?.peers, snapshot != publishedTrustSnapshot else { return }
        publishedTrustSnapshot = snapshot
        publishPaired((try? CoreTrust.peerIDs(snapshot, direction: .outbound)) ?? [],
                      clients: (try? CoreTrust.peerIDs(snapshot, direction: .inbound)) ?? [])
    }

    private func publishPaired(_ trusted: Set<String>, clients: Set<String>) {
        lastEndpoints = trust?.lastEndpoints ?? [:]
        hostModels = hostModels.filter { trusted.contains($0.key) }
        wallpapers = wallpapers.filter { trusted.contains($0.key) }
        tailscaleAddresses.retain(trusted)
        library.retainPaired(trusted)
        catalogRefresh = catalogRefresh.filter { trusted.contains($0.key) }
        func devices(for peers: Set<String>) -> [RemoteDevice] {
            peers.map { RemoteDevice(id: $0, name: displayName($0)) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        paired = devices(for: trusted)
        sharedFolders = sharedFolders.filter { clients.contains($0.key) }
        pairedClients = devices(for: clients)
        updateHostPolicies()
        for peer in clients { approvedHostPeers.removeValue(forKey: peer) }
    }

    private func rememberEndpoint(_ payload: [String: Any], for peer: String) {
        guard let trust, let authenticatedPeer = payload["peer"] as? String else { return }
        do {
            try trust.saveEndpoint(payload["endpoint"] as? String, for: peer, authenticatedPeer: authenticatedPeer)
            let endpoints = trust.lastEndpoints
            if lastEndpoints != endpoints { lastEndpoints = endpoints }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func stop() {
        sharedDrive.stop()
        sharedFolders.removeAll()
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        clearInterruptedWindows()
        #endif
        pairingExpiry?.cancel()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        stopPresenceMonitor()
        stopRouterPortMapper()
        stopHostSignalingDaemon()
        closeSignalingBridges()
        clearTailscaleProbe()
        setClipboardAllowed(false)
        cloudflarePresenceTask?.cancel()
        cloudflarePresenceTask = nil
        cloudflarePresenceHosts = [:]
        presenceRefresh?.cancel()
        presenceRefresh = nil
        refreshingPeer = nil
        presenceHosts = [:]
        lanDevices = [:]
        closeRemoteWindows()
        hostBackend?.stop()
        trust?.stopSaving()
        if let handle, let context {
            let handleAddress = UInt(bitPattern: handle)
            let contextAddress = UInt(bitPattern: context)
            enqueueHostTeardown {
                sra_destroy(OpaquePointer(bitPattern: handleAddress))
                if let context = UnsafeMutableRawPointer(bitPattern: contextAddress) {
                    Unmanaged<EventContext>.fromOpaque(context).release()
                }
            }
        }
        handle = nil
        context = nil
        generation = UUID()
        trust = nil
        lastEndpoints = [:]
        publishedTrustSnapshot = nil
        paired = []
        pairedClients = []
        prompt = nil
        promptQueue = []
        approvedHostPeers = [:]
        library = RemoteAppLibrary()
        catalogRequests = [:]
        catalogRefresh = [:]
        activeApplications = []
        hostBackend = nil
        connected = nil
        connectionRoute = nil
        deviceID = nil
        hostPort = nil
        disconnecting = false
        resetConnectionAttempt()
        lastDisconnectedHost = nil
        automaticHosts.enabled = true
        devices = []
        hosting = false
        hostPeers = []
        addresses = [:]
        found = [:]
    }
}
