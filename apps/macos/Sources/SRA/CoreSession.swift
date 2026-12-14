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

    init(_ session: CoreSession, generation: UUID) {
        self.session = session
        self.generation = generation
    }
}

@MainActor
final class CoreSession: ObservableObject {
    @Published private(set) var devices: [RemoteDevice] = []
    @Published private(set) var hosting = false
    @Published private(set) var hostPeers: [RemoteDevice] = []
    @Published private(set) var paired: [RemoteDevice] = []
    @Published private(set) var prompt: PairingPrompt?
    @Published private(set) var connected: String?
    @Published private(set) var disconnecting = false
    @Published private(set) var applications: [RemoteApp] = []
    @Published var error: String?

    private let profile: String
    private let name: String
    private let defaults: UserDefaults
    weak var model: AppModel?
    private var hostBackend: MacHostBackend?
    private var handle: OpaquePointer?
    private var context: UnsafeMutableRawPointer?
    private var generation = UUID()
    private var trust: CoreTrust?
    private var addresses: [String: String] = [:]
    private var found: [String: (RemoteDevice, String)] = [:]
    private var names: [String: String]
    @Published private(set) var connecting: String?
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
                    }, nil, context)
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
        hostBackend = MacHostBackend(model: model)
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
            if let id = connected, let list = payload["AppList"] as? [String: Any],
               let catalog = RemoteApp.catalog(from: list, device: RemoteDevice(id: id, name: displayName(id))),
               catalog != applications {
                applications = catalog
            }
        case "reconnecting":
            connecting = connected
            connected = nil
            explicitlyPairing = false
        case "disconnected":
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
