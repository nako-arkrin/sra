import CSRA
import Foundation

struct PairingPrompt: Identifiable {
    static let lifetime: Duration = .seconds(30)

    let id: UInt64
    let peer: String
    let device: String
    let code: String
    let host: Bool
    let deadline: ContinuousClock.Instant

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

    mutating func forget(_ peer: String) {
        manualHosts.insert(peer)
    }

    func nextHost(in devices: [RemoteDevice], trusted: Set<String>) -> RemoteDevice? {
        guard enabled else { return nil }
        return devices.first { trusted.contains($0.id) && !manualHosts.contains($0.id) }
    }
}

private final class EventContext {
    weak var session: CoreSession?
    let generation: UUID
    let frames = RemoteFrameInbox()

    init(_ session: CoreSession, generation: UUID) {
        self.session = session
        self.generation = generation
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
    @Published private(set) var hostPeers: [RemoteDevice] = []
    @Published private(set) var paired: [RemoteDevice] = []
    @Published private(set) var prompt: PairingPrompt?
    @Published private(set) var connected: String?
    @Published private(set) var disconnecting = false
    @Published private(set) var applications: [RemoteApp] = []
    @Published private(set) var remoteInputPaused = false
    @Published var error: String?

    private let profile: String
    private let name: String
    private let defaults: UserDefaults
    weak var model: AppModel?
    private var hostBackend: MacHostBackend?
    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
    private var pendingWindows: [UInt64: (surface: RemoteSurface, frame: RemoteFrameInbox.Frame?)] = [:]
    private var windowSurfaces: [UInt64: RemoteSurface] = [:]
    private var detachedWindows = DetachedProxyWindows()
    private var remoteWindows: [UInt64: String] = [:]
    private var activeProxyWindows: Set<UInt64> = []
    private var proxies: [String: (token: UUID, proxy: RemoteProxy)] = [:]
    #endif
    private var handle: OpaquePointer?
    private var context: UnsafeMutableRawPointer?
    private var generation = UUID()
    private var trust: CoreTrust?
    private var addresses: [String: String] = [:]
    private var found: [String: (RemoteDevice, String)] = [:]
    private var names: [String: String]
    @Published private(set) var connecting: String?
    @Published private(set) var filesAllowed = false
    @Published var pendingOpenFileURL: URL?
    @Published var fileTransferStatus: String?
    private var nextTransferID: UInt64 = 1
    private var automaticHosts: AutomaticHostSelection {
        didSet {
            if oldValue.manualHosts != automaticHosts.manualHosts {
                defaults.set(automaticHosts.manualHosts.sorted(), forKey: "requiresManualPairing")
            }
        }
    }
    private var explicitlyPairing = false
    private var lastDisconnectedHost: String?
    private var role: DeviceRole?
    private var timer: Task<Void, Never>?
    @Published private var promptQueue: [PairingPrompt] = []
    private var approvedHostPeers: [String: ContinuousClock.Instant] = [:]

    var hasHostPairingRequest: Bool {
        (prompt?.host == true && (prompt?.secondsRemaining() ?? 0) > 0)
            || promptQueue.contains { $0.host && $0.secondsRemaining() > 0 }
    }

    init(profile: String, name: String, defaults: UserDefaults) {
        self.profile = profile
        self.name = name
        self.defaults = defaults
        names = defaults.dictionary(forKey: "pairedDeviceNames") as? [String: String] ?? [:]
        automaticHosts = AutomaticHostSelection(manualHosts: Set(defaults.stringArray(forKey: "requiresManualPairing") ?? []))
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
            let seed: Data
            do {
                seed = try trust.seed()
            } catch {
                try? FileManager.default.removeItem(at: trust.directory)
                throw error
            }
            let context = Unmanaged.passRetained(EventContext(self, generation: generation)).toOpaque()
            let handle = seed.withUnsafeBytes { bytes in
                trust.allowlist.path.withCString { path in
                    sra_create(bytes.bindMemory(to: UInt8.self).baseAddress, path, { context, json, count in
                        guard let context, let json, count <= Int.max else { return }
                        let contextObject = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
                        let data = Data(bytes: json, count: Int(count))
                        DispatchQueue.main.async {
                            contextObject.session?.event(data, generation: contextObject.generation)
                        }
                    }, Self.experimentalRemoteWindows ? { context, window, width, height, rgba, count in
                        guard let context, let rgba, width > 0, height > 0, width <= 4096, height <= 2160,
                              count == UInt(width) * UInt(height) * 4 else { return }
                        let owner = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
                        if owner.frames.append(window: window, frame: .init(bytes: Data(bytes: rgba, count: Int(count)),
                                                                            width: Int(width), height: Int(height))) {
                            DispatchQueue.main.async {
                                let frames = owner.frames.drain()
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
                try? FileManager.default.removeItem(at: trust.directory)
                throw CoreError.failed
            }
            self.handle = handle
            self.context = context
            self.trust = trust
            publishPaired()
            if role?.hosts == true { startHost(handle, context: context) }
            if connects { _ = sra_discover(handle, 1_500) }
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled, let self else { return }
                    self.expirePairingPrompts()
                    self.pollTrust()
                }
            }
        } catch {
            self.error = error.localizedDescription
            stop()
        }
    }

    private func startHost(_ handle: OpaquePointer, context: UnsafeMutableRawPointer) {
        guard let model else { return }
        let generation = self.generation
        hostBackend = MacHostBackend(model: model, peerIsTrusted: { [weak self] peer in
            guard let self, self.generation == generation, let handle = self.handle else { return false }
            return sra_peer_is_trusted(handle, peer)
        })
        let result = sra_start_host(handle, 0, name, { context, op, opSize, body, bodySize, reply, replyContext in
            guard let context, let op, let body, opSize <= 128, bodySize <= 64 * 1024,
                  !Thread.isMainThread else { return -1 }
            let eventContext = Unmanaged<EventContext>.fromOpaque(context).takeUnretainedValue()
            let operation = String(decoding: UnsafeBufferPointer(start: op, count: Int(opSize)), as: UTF8.self)
            let request = Data(bytes: body, count: Int(bodySize))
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
        }, context)
        guard result == 0 else {
            hostBackend = nil
            error = CoreError.failed.localizedDescription
            return
        }
        updateHostPolicies()
    }

    private func stopHost(_ handle: OpaquePointer) {
        if let prompt, prompt.host { _ = sra_pair_approve(handle, prompt.id, false) }
        for pending in promptQueue where pending.host { _ = sra_pair_approve(handle, pending.id, false) }
        promptQueue.removeAll { $0.host }
        if prompt?.host == true { prompt = promptQueue.isEmpty ? nil : promptQueue.removeFirst() }
        _ = sra_stop_host(handle)
        approvedHostPeers = [:]
        hostBackend?.stop()
        hostBackend = nil
        hosting = false
        hostPeers = []
    }

    func pair(_ device: RemoteDevice) {
        guard connected == nil, connecting == nil, !disconnecting else {
            error = String(localized: "Disconnect from the current Mac before connecting to another.")
            return
        }
        connect(device, explicitly: true)
    }

    func disconnect() {
        disconnect(pauseAutomaticConnections: true)
    }

    private func disconnect(pauseAutomaticConnections: Bool) {
        guard let handle, connected != nil || connecting != nil, !disconnecting else { return }
        guard sra_client_send(handle, #"{"command":"disconnect"}"#) == 0 else {
            error = CoreError.failed.localizedDescription
            return
        }
        disconnecting = true
        if pauseAutomaticConnections { automaticHosts.enabled = false }
        if prompt?.host == false { answer(false) }
        promptQueue.removeAll { !$0.host }
    }

    func answer(_ approved: Bool) {
        guard let handle, let prompt else { return }
        guard prompt.secondsRemaining() > 0 else {
            expirePairingPrompts()
            return
        }
        if approved && prompt.host {
            approvedHostPeers[prompt.peer] = .now.advanced(by: PairingPrompt.lifetime)
            updateHostPolicy(for: prompt.peer)
        }
        self.prompt = promptQueue.isEmpty ? nil : promptQueue.removeFirst()
        if sra_pair_approve(handle, prompt.id, approved) != 0 {
            approvedHostPeers.removeValue(forKey: prompt.peer)
            if approved { showPairingExpired() }
        }
    }

    private func expirePairingPrompts() {
        guard let handle else { return }
        let now = ContinuousClock.now
        promptQueue.removeAll { pending in
            guard pending.secondsRemaining(at: now) == 0 else { return false }
            _ = sra_pair_approve(handle, pending.id, false)
            return true
        }
        guard let prompt, prompt.secondsRemaining(at: now) == 0 else { return }
        self.prompt = promptQueue.isEmpty ? nil : promptQueue.removeFirst()
        if !prompt.host { explicitlyPairing = false }
        _ = sra_pair_approve(handle, prompt.id, false)
        showPairingExpired()
    }

    private func showPairingExpired() {
        error = String(localized: "The pairing code expired. Start pairing again.")
    }

    func updateHostPolicies() {
        approvedHostPeers = approvedHostPeers.filter { $0.value > .now }
        for peer in Set(paired.map(\.id)).union(approvedHostPeers.keys) {
            updateHostPolicy(for: peer)
        }
    }

    private func updateHostPolicy(for peer: String) {
        guard role?.hosts == true, let handle, let policy = model?.policy,
              let data = try? JSONSerialization.data(withJSONObject: policy.wireValue(for: peer)) else { return }
        _ = sra_set_peer_policy(handle, peer, String(decoding: data, as: UTF8.self))
    }

    private func requestCatalog() {
        guard let handle, connected != nil, !disconnecting else { return }
        _ = sra_client_send(handle, #"{"command":"list_apps"}"#)
    }

    func launch(_ app: RemoteApp) {
        guard Self.experimentalRemoteWindows, connected == app.device.id, applications.contains(app) else { return }
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        let detached = detachedWindows.take(appID: app.id)
        if !detached.isEmpty {
            for surface in detached {
                pendingWindows[surface.id] = (surface, nil)
                sendRemoteCommand(["command": "restore", "window": surface.id])
            }
            return
        }
        #endif
        sendRemoteCommand(["command": "launch", "app": app.id])
    }

    func openFile(_ url: URL, with app: RemoteApp) {
        guard connected == app.device.id, applications.contains(app) else { return }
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
        if let permission = payload["FilePermission"] as? [String: Any],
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
        case "transfer_queue_full":
            return String(localized: "Too many files were queued at once. Send fewer files at a time and try again.")
        default:
            return reason
        }
    }

    @discardableResult
    private func sendRemoteCommand(_ command: [String: Any]) -> Bool {
        guard let handle, connected != nil, !disconnecting,
              let data = try? JSONSerialization.data(withJSONObject: command) else { return false }
        return sra_client_send(handle, String(decoding: data, as: UTF8.self)) == 0
    }

    private func applyWindowEvent(_ payload: [String: Any]) {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        if let raw = payload["WindowCreate"], let data = try? JSONSerialization.data(withJSONObject: raw),
           let surface = try? JSONDecoder().decode(RemoteSurface.self, from: data),
           remoteWindows[surface.id] == nil, pendingWindows.count < 8 {
            windowSurfaces[surface.id] = surface
            pendingWindows[surface.id] = (surface, nil)
        } else if let destroy = payload["WindowDestroy"] as? [String: Any],
                  let id = (destroy["window"] as? [String: NSNumber])?["value"]?.uint64Value {
            windowSurfaces.removeValue(forKey: id)
            detachedWindows.remove(id)
            removeRemoteWindow(id)
        } else if let resize = payload["WindowResize"] as? [String: Any],
                  let id = (resize["window"] as? [String: NSNumber])?["value"]?.uint64Value,
                  let bounds = resize["bounds"] as? [String: Int], let w = bounds["width"], let h = bounds["height"] {
            pendingWindows[id]?.surface.bounds = .init(width: w, height: h)
            windowSurfaces[id]?.bounds = .init(width: w, height: h)
            detachedWindows.resize(id, bounds: .init(width: w, height: h))
            if let app = remoteWindows[id] {
                proxies[app]?.proxy.channel.send(.init(kind: .resize, id: id, width: w, height: h))
            }
        } else if let rejection = payload["RequestRejected"] as? [String: Any],
                  let reason = rejection["reason"] as? String, !reason.isEmpty {
            switch reason {
            case "local_input_active": remoteInputPaused = !activeProxyWindows.isEmpty
            case "local_input_resumed": remoteInputPaused = false
            default: error = Self.windowRejection(reason)
            }
        }
        #endif
    }

    static func windowRejection(_ reason: String) -> String {
        switch reason {
        case "screen_recording_denied": return String(localized: "Host has not authorized Screen Recording.")
        case "input_target_unavailable":
            return String(localized: "Input was not sent because the Host could not verify the target window.")
        default: return reason
        }
    }

    private func displayRemoteFrame(_ frame: RemoteFrameInbox.Frame, window: UInt64) {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        if let app = remoteWindows[window] {
            proxies[app]?.proxy.channel.display(frame, id: window)
        } else if pendingWindows[window] != nil {
            pendingWindows[window]?.frame = frame
            openPendingWindow(window)
        }
        #endif
    }

    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
    private func openPendingWindow(_ id: UInt64) {
        guard let (surface, pendingFrame) = pendingWindows[id], let frame = pendingFrame,
              let app = applications.first(where: { $0.id == surface.app?.value }) else { return }
        pendingWindows.removeValue(forKey: id)
        do {
            if proxies[app.id] == nil {
                let token = UUID()
                let proxy = try RemoteProxy(app: app) { [weak self] message in
                    guard let self, self.proxies[app.id]?.token == token else { return }
                    self.proxyEvent(message, appID: app.id)
                } ended: { [weak self] in
                    guard let self, self.proxies[app.id]?.token == token else { return }
                    self.proxies.removeValue(forKey: app.id)
                    for id in self.remoteWindows.keys.filter({ self.remoteWindows[$0] == app.id }) {
                        self.remoteWindows.removeValue(forKey: id)
                        self.deactivateProxy(id)
                        if let surface = self.windowSurfaces[id] { self.detachedWindows.insert(surface) }
                        self.sendRemoteCommand(["command": "minimize", "window": id])
                    }
                }
                proxies[app.id] = (token, proxy)
            }
            remoteWindows[id] = app.id
            if let channel = proxies[app.id]?.proxy.channel {
                channel.send(.init(kind: .open, id: id, surface: surface))
                channel.display(frame, id: id)
                activeProxyWindows.insert(id)
                sendRemoteCommand(["command": "restore", "window": id])
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func removeRemoteWindow(_ id: UInt64) {
        pendingWindows.removeValue(forKey: id)
        deactivateProxy(id)
        guard let app = remoteWindows.removeValue(forKey: id) else { return }
        if remoteWindows.values.contains(app) {
            proxies[app]?.proxy.channel.send(.init(kind: .close, id: id))
        } else {
            proxies.removeValue(forKey: app)?.proxy.stop()
        }
    }

    private func deactivateProxy(_ id: UInt64) {
        activeProxyWindows.remove(id)
        if activeProxyWindows.isEmpty { remoteInputPaused = false }
    }

    private func proxyEvent(_ message: ProxyMessage, appID: String) {
        if message.kind == .dropFiles, let drop = message.fileDrop {
            if message.id == 0 {
                if let app = applications.first(where: { $0.id == appID }) {
                    for path in drop.paths {
                        openFile(URL(fileURLWithPath: path), with: app)
                    }
                }
            } else if remoteWindows[message.id] == appID {
                dropFiles(drop)
            }
            return
        }
        guard remoteWindows[message.id] == appID else { return }
        switch message.kind {
        case .input:
            guard let input = message.input, input.window.value == message.id,
                  let data = try? JSONEncoder().encode(input),
                  let event = try? JSONSerialization.jsonObject(with: data) else { return }
            sendRemoteCommand(["command": "input", "event": event])
        case .close, .minimize:
            deactivateProxy(message.id)
            if message.kind == .close {
                if let surface = windowSurfaces[message.id] { detachedWindows.insert(surface) }
                removeRemoteWindow(message.id)
            }
            sendRemoteCommand(["command": "minimize", "window": message.id])
        case .restore:
            activeProxyWindows.insert(message.id)
            sendRemoteCommand(["command": "restore", "window": message.id])
        default: break
        }
    }
    #endif

    private func closeRemoteWindows() {
        remoteInputPaused = false
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        pendingWindows.removeAll()
        windowSurfaces.removeAll()
        detachedWindows = DetachedProxyWindows()
        remoteWindows.removeAll()
        activeProxyWindows.removeAll()
        let active = proxies
        proxies.removeAll()
        active.values.forEach { $0.proxy.stop() }
        #endif
    }

    func forget(_ device: RemoteDevice) {
        guard let handle, sra_revoke_peer(handle, device.id) == 0 else {
            error = CoreError.failed.localizedDescription
            return
        }
        automaticHosts.forget(device.id)
        approvedHostPeers.removeValue(forKey: device.id)
        if connected == device.id || connecting == device.id {
            disconnect(pauseAutomaticConnections: false)
        }
        pollTrust()
    }

    private func connect(_ device: RemoteDevice, explicitly: Bool) {
        guard let handle, let address = addresses[device.id], connecting == nil, connected == nil, !disconnecting else {
            if explicitly { error = CoreError.failed.localizedDescription }
            return
        }
        let result = explicitly
            ? sra_start_client(handle, address, device.id)
            : sra_start_client_trusted(handle, address, device.id)
        if result == 0 {
            connecting = device.id
            lastDisconnectedHost = nil
            explicitlyPairing = explicitly
            names[device.id] = device.name
            defaults.set(names, forKey: "pairedDeviceNames")
        } else if !explicitly && result == SRA_ERR_NOT_PAIRED {
            automaticHosts.forget(device.id)
        } else if explicitly {
            error = CoreError.failed.localizedDescription
        }
    }

    private func event(_ raw: Data, generation: UUID) {
        guard generation == self.generation, let handle,
              let envelope = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let kind = envelope["event"] as? String else { return }
        let payload = envelope["data"] as? [String: Any] ?? [:]
        if let hostGeneration = (payload["host_generation"] as? NSNumber)?.uint64Value,
           hostGeneration != 0, hostGeneration != sra_host_generation(handle) { return }
        switch kind {
        case "host_started":
            hosting = true
        case "host_peer":
            guard let peer = payload["peer"] as? String, let connected = payload["connected"] as? Bool else { return }
            hostPeers.removeAll { $0.id == peer }
            if connected { hostPeers.append(RemoteDevice(id: peer, name: displayName(peer))) }
        case "discovered":
            guard let id = payload["device"] as? String, let name = payload["name"] as? String,
                  let address = payload["address"] as? String, !address.contains("[") else { return }
            found[id] = (RemoteDevice(id: id, name: name), address)
        case "discovery_ended":
            devices = found.values.map(\.0).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            addresses = found.mapValues(\.1)
            found = [:]
            if let known = automaticHosts.nextHost(in: devices, trusted: trust?.trustedIDs ?? []) {
                connect(known, explicitly: false)
            }
            requestCatalog()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.generation == generation, let handle = self.handle else { return }
                _ = sra_discover(handle, 1_500)
            }
        case "pairing":
            guard let token = (payload["token"] as? NSNumber)?.uint64Value,
                  let peer = payload["peer"] as? String, let code = payload["code"] as? String,
                  let role = payload["role"] as? String else { return }
            let host = role == "host"
            if !host && !explicitlyPairing && connecting == peer {
                automaticHosts.manualHosts.insert(peer)
            }
            if (!host && (!explicitlyPairing || disconnecting)) || promptQueue.count >= 3 {
                _ = sra_pair_approve(handle, token, false)
                return
            }
            let request = PairingPrompt(id: token, peer: peer, device: displayName(peer), code: code, host: host,
                                        deadline: .now.advanced(by: PairingPrompt.lifetime))
            if prompt == nil { prompt = request } else { promptQueue.append(request) }
        case "connected":
            connected = connecting ?? connected
            if let connected { automaticHosts.manualHosts.remove(connected) }
            connecting = nil
            explicitlyPairing = false
            pollTrust()
            requestCatalog()
        case "protocol":
            if connected != nil { applyFileEvent(payload) }
            if Self.experimentalRemoteWindows, connected != nil { applyWindowEvent(payload) }
            if let id = connected, let list = payload["AppList"] as? [String: Any],
               let catalog = RemoteApp.catalog(from: list, device: RemoteDevice(id: id, name: displayName(id))),
               catalog != applications {
                applications = catalog
                #if DEBUG || SRA_EXPERIMENTAL_TRIAL
                for id in Array(pendingWindows.keys) { openPendingWindow(id) }
                #endif
            }
        case "reconnecting":
            closeRemoteWindows()
            filesAllowed = false
            fileTransferStatus = nil
            connecting = connected
            connected = nil
            explicitlyPairing = false
        case "disconnected":
            closeRemoteWindows()
            filesAllowed = false
            fileTransferStatus = nil
            lastDisconnectedHost = connecting ?? connected
            applications = []
            disconnecting = false
            connecting = nil
            connected = nil
            explicitlyPairing = false
        case "error":
            if payload["code"] as? Int32 == SRA_ERR_NOT_PAIRED,
               let peer = connecting ?? lastDisconnectedHost {
                automaticHosts.forget(peer)
            }
            if explicitlyPairing && !disconnecting {
                if prompt?.host == false {
                    prompt = promptQueue.isEmpty ? nil : promptQueue.removeFirst()
                }
                promptQueue.removeAll { !$0.host }
                error = envelope["data"] as? String ?? CoreError.failed.localizedDescription
            }
            disconnecting = false
            connecting = nil
            explicitlyPairing = false
        default:
            break
        }
    }

    private func displayName(_ id: String) -> String {
        names[id] ?? String(localized: "Mac · \(String(id.prefix(8)))")
    }

    private func pollTrust() {
        do {
            if try trust?.update() == true { publishPaired() }
        } catch {
            self.error = error.localizedDescription
            timer?.cancel()
        }
    }

    private func publishPaired() {
        paired = (trust?.trustedIDs ?? []).map { RemoteDevice(id: $0, name: displayName($0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        updateHostPolicies()
        for peer in paired { approvedHostPeers.removeValue(forKey: peer.id) }
    }

    private func stop() {
        timer?.cancel()
        closeRemoteWindows()
        hostBackend?.stop()
        if let handle, let context {
            let directory = trust?.directory
            let handleAddress = UInt(bitPattern: handle)
            let contextAddress = UInt(bitPattern: context)
            DispatchQueue.global(qos: .utility).async {
                sra_destroy(OpaquePointer(bitPattern: handleAddress))
                if let context = UnsafeMutableRawPointer(bitPattern: contextAddress) {
                    Unmanaged<EventContext>.fromOpaque(context).release()
                }
                if let directory { try? FileManager.default.removeItem(at: directory) }
            }
        }
        handle = nil
        context = nil
        generation = UUID()
        trust = nil
        prompt = nil
        promptQueue = []
        approvedHostPeers = [:]
        applications = []
        hostBackend = nil
        connected = nil
        connecting = nil
        disconnecting = false
        explicitlyPairing = false
        lastDisconnectedHost = nil
        automaticHosts.enabled = true
        devices = []
        hosting = false
        hostPeers = []
        addresses = [:]
        found = [:]
    }
}
