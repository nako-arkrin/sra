import CSRA
import Foundation

struct PairingPrompt: Identifiable {
    let id: UInt64
    let device: String
    let code: String
    let host: Bool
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
    @Published private(set) var paired: [RemoteDevice] = []
    @Published private(set) var prompt: PairingPrompt?
    @Published private(set) var connected: String?
    @Published var error: String?

    private let profile: String
    private let name: String
    private let defaults: UserDefaults
    private var handle: OpaquePointer?
    private var context: UnsafeMutableRawPointer?
    private var generation = UUID()
    private var trust: CoreTrust?
    private var addresses: [String: String] = [:]
    private var found: [String: (RemoteDevice, String)] = [:]
    private var names: [String: String]
    private var connecting: String?
    private var explicitlyPairing = false
    private var role: DeviceRole?
    private var timer: Task<Void, Never>?
    private var promptQueue: [PairingPrompt] = []

    init(profile: String, name: String, defaults: UserDefaults) {
        self.profile = profile
        self.name = name
        self.defaults = defaults
        names = defaults.dictionary(forKey: "pairedDeviceNames") as? [String: String] ?? [:]
    }

    func start(role: DeviceRole) {
        guard role != self.role || handle == nil else { return }
        stop()
        self.role = role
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
            if role.hosts && sra_start_host(handle, 0, name, nil, nil) != 0 { throw CoreError.failed }
            if role.connects { _ = sra_discover(handle, 1_500) }
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled, let self else { return }
                    self.pollTrust()
                }
            }
        } catch {
            self.error = error.localizedDescription
            stop()
        }
    }

    func pair(_ device: RemoteDevice) {
        connect(device, explicitly: true)
    }

    func answer(_ approved: Bool) {
        guard let handle, let prompt else { return }
        self.prompt = promptQueue.isEmpty ? nil : promptQueue.removeFirst()
        if sra_pair_approve(handle, prompt.id, approved) != 0 {
            error = CoreError.failed.localizedDescription
        }
    }

    func forget(_ device: RemoteDevice) {
        guard let handle, sra_revoke_peer(handle, device.id) == 0 else {
            error = CoreError.failed.localizedDescription
            return
        }
        if connected == device.id || connecting == device.id {
            _ = sra_client_send(handle, #"{"command":"disconnect"}"#)
        }
        pollTrust()
    }

    private func connect(_ device: RemoteDevice, explicitly: Bool) {
        guard let handle, let address = addresses[device.id], connecting == nil, connected == nil else { return }
        if sra_start_client(handle, address, device.id) == 0 {
            connecting = device.id
            explicitlyPairing = explicitly
            names[device.id] = device.name
            defaults.set(names, forKey: "pairedDeviceNames")
        } else if explicitly {
            error = CoreError.failed.localizedDescription
        }
    }

    private func event(_ raw: Data, generation: UUID) {
        guard generation == self.generation, let handle,
              let envelope = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let kind = envelope["event"] as? String else { return }
        let payload = envelope["data"] as? [String: Any] ?? [:]
        switch kind {
        case "discovered":
            guard let id = payload["device"] as? String, let name = payload["name"] as? String,
                  let address = payload["address"] as? String, !address.contains("[") else { return }
            found[id] = (RemoteDevice(id: id, name: name), address)
        case "discovery_ended":
            devices = found.values.map(\.0).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            addresses = found.mapValues(\.1)
            found = [:]
            if let known = devices.first(where: { trust?.trustedIDs.contains($0.id) == true }) {
                connect(known, explicitly: false)
            }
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
            if (!host && !explicitlyPairing) || promptQueue.count >= 3 {
                _ = sra_pair_approve(handle, token, false)
                return
            }
            let request = PairingPrompt(id: token, device: displayName(peer), code: code, host: host)
            if prompt == nil { prompt = request } else { promptQueue.append(request) }
        case "connected":
            connected = connecting ?? connected
            connecting = nil
            pollTrust()
        case "reconnecting":
            connecting = connected
            connected = nil
            explicitlyPairing = false
        case "disconnected":
            connecting = nil
            connected = nil
            explicitlyPairing = false
        case "error":
            if explicitlyPairing { error = envelope["data"] as? String ?? CoreError.failed.localizedDescription }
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
        connected = nil
        connecting = nil
        devices = []
        addresses = [:]
        found = [:]
    }
}
