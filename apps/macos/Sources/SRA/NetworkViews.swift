import AppKit
import SwiftUI

extension ConnectionRoute {
    var title: LocalizedStringKey {
        switch self {
        case .lan: "Local Network"
        case .direct: "Direct Connection"
        case .tailscale: "Tailscale"
        case .holePunch: "Auto Hole Punch"
        case .relay: "Self-Hosted Relay"
        }
    }

    var icon: String {
        switch self {
        case .lan: "wifi"
        case .direct: "arrow.left.arrow.right"
        case .tailscale: "network"
        case .holePunch: "bolt.horizontal.circle"
        case .relay: "server.rack"
        }
    }
}

struct NetworkSettings: View {
    @ObservedObject var core: CoreSession
    let role: DeviceRole
    @State private var address = ""
    @State private var relayID = ""
    @State private var signalingURL = ""
    @State private var signalingToken = ""
    @State private var portText = ""
    @State private var publicIPv6: [String] = []
    @State private var publicIPv4: String?
    @State private var probingPublicIP = false
    @State private var showRelay = false
    @State private var showError = false

    private var configuration: RelayConfiguration? { RelayConfiguration(address: address, id: relayID) }
    private var signalingConfig: CloudflareSignalingConfiguration? {
        CloudflareSignalingConfiguration(urlString: signalingURL, token: signalingToken)
    }
    private var parsedPort: UInt16?? {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "0" { return .some(nil) }
        guard let value = UInt16(trimmed), value != 0 else { return nil }
        return .some(value)
    }
    private var portDirty: Bool {
        guard let parsedPort else { return false }
        return parsedPort != core.preferredHostPort
    }

    var body: some View {
        Form {
            Section("Connection") {
                LabeledContent("Connection Priority") { Text("Direct First") }
                LabeledContent("Current Route") {
                    if let route = core.connectionRoute {
                        HStack(spacing: 6) {
                            Label(route.title, systemImage: route.icon)
                            if route == .holePunch, let peerEndpoint = core.holePunchPeerEndpoint {
                                Text("Direct · \(peerEndpoint)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.green)
                            }
                            if route == .tailscale, let path = core.tailscalePath {
                                switch path {
                                case .probing:
                                    ProgressView().controlSize(.small)
                                    Text("Hole Punching…").font(.caption).foregroundStyle(.secondary)
                                case .direct(_, let rtt):
                                    Text(rtt.map { "Direct · \($0) ms" } ?? "Direct")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                case .relay(let region, let rtt):
                                    Text(rtt.map { "DERP (\(region)) · \($0) ms" } ?? "DERP (\(region))")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                    Button("Retry") { core.retryTailscaleHolePunch() }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                case .unknown:
                                    Button("Retry") { core.retryTailscaleHolePunch() }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                }
                            }
                        }
                    } else if core.reconnecting {
                        Text("Reconnecting…")
                    } else if core.connecting != nil {
                        Text("Connecting…")
                    } else {
                        Text(core.connected == nil ? "Not Connected" : "Unknown")
                    }
                }
                Text("SRA tries available local, direct (IPv4/IPv6/DDNS), and Tailscale addresses in parallel and uses the first connection that verifies the host's identity. No relay server is required.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let id = core.deviceID {
                Section("This Mac") {
                    if let shortCode = NetworkAddresses.shortPairingCode(for: id) {
                        LabeledContent("Short Pairing Code") {
                            HStack(spacing: 6) {
                                Text(shortCode)
                                    .font(.body.monospaced().bold())
                                    .textSelection(.enabled)
                                copyButton(shortCode)
                            }
                        }
                    }
                    LabeledContent("Device ID") {
                        HStack(spacing: 6) {
                            Text(id)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            copyButton(id)
                        }
                    }
                    if role.hosts {
                        LabeledContent("Fixed UDP Port") {
                            HStack(spacing: 8) {
                                TextField("", text: $portText, prompt: Text("Auto"))
                                    .frame(width: 90)
                                    .multilineTextAlignment(.trailing)
                                Button("Apply") {
                                    if let parsedPort { core.applyPreferredHostPort(parsedPort) }
                                }
                                .disabled(!portDirty)
                            }
                        }
                        if let port = core.hostPort {
                            LabeledContent("Current UDP Port") {
                                Text(String(port)).monospacedDigit()
                            }
                            Toggle(
                                "Auto Router Port Mapping (UPnP / NAT-PMP)",
                                isOn: Binding(
                                    get: { core.autoRouterPortMapping },
                                    set: { core.setAutoRouterPortMapping($0) }
                                )
                            )
                            LabeledContent("Router Port Mapping") {
                                switch core.routerPortMappingState {
                                case .idle:
                                    Text("Off").foregroundStyle(.secondary)
                                case .mapping:
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.small)
                                        Text("Mapping…").foregroundStyle(.secondary)
                                    }
                                case .mappedPublic(let endpoint, let proto):
                                    HStack(spacing: 6) {
                                        Text("\(endpoint) (\(proto))")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.green)
                                            .textSelection(.enabled)
                                        copyButton(endpoint)
                                    }
                                case .doubleNAT(let endpoint, let proto):
                                    Text("Double NAT · \(endpoint) (\(proto))")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.orange)
                                        .textSelection(.enabled)
                                case .unavailable:
                                    Text("Unavailable (UPnP / NAT-PMP Off)").foregroundStyle(.secondary)
                                }
                            }
                            ForEach(publicIPv6, id: \.self) { ip in
                                let endpoint = "[\(ip)]:\(port)"
                                LabeledContent(ip == publicIPv6.first ? "Public IPv6" : "") {
                                    HStack(spacing: 6) {
                                        Text(endpoint)
                                            .font(.caption.monospaced())
                                            .textSelection(.enabled)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        copyButton(endpoint)
                                    }
                                }
                            }
                            if publicIPv6.isEmpty {
                                LabeledContent("Public IPv6") {
                                    Text("Not Detected").foregroundStyle(.secondary)
                                }
                            }
                            LabeledContent("Public IPv4") {
                                HStack(spacing: 6) {
                                    if probingPublicIP {
                                        ProgressView().controlSize(.small)
                                    } else if let publicIPv4 {
                                        let endpoint = "\(publicIPv4):\(port)"
                                        Text(endpoint)
                                            .font(.caption.monospaced())
                                            .textSelection(.enabled)
                                        copyButton(endpoint)
                                    } else {
                                        Text("Unavailable").foregroundStyle(.secondary)
                                    }
                                    Button {
                                        refreshPublicAddresses()
                                    } label: {
                                        Image(systemName: "arrow.clockwise")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(probingPublicIP)
                                    .help(Text("Refresh"))
                                }
                            }
                            Text("For public direct access, allow this UDP port in your router firewall (IPv6) or configure UDP port forwarding (IPv4). You can also connect via a DDNS domain name.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Cloudflare Hole-Punch Signaling") {
                LabeledContent("Signaling Status") {
                    if role.hosts {
                        switch core.hostSignalingState {
                        case .off:
                            Text(core.cloudflareSignaling == nil ? "Not Configured" : "Idle")
                                .foregroundStyle(.secondary)
                        case .connecting:
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Connecting…").foregroundStyle(.secondary)
                            }
                        case .connected:
                            Text("Connected").foregroundStyle(.green)
                        case .failed(let message):
                            Text(message).foregroundStyle(.orange)
                        }
                    } else {
                        Text(core.cloudflareSignaling == nil ? "Not Configured" : "Ready")
                            .foregroundStyle(core.cloudflareSignaling == nil ? Color.secondary : Color.green)
                    }
                }
                TextField("Worker URL", text: $signalingURL, prompt: Text(verbatim: "https://signal.example.com"))
                SecureField("Access Token (Optional)", text: $signalingToken, prompt: Text("Leave blank if unset"))
                Text("Coordinates serverless WebSocket NAT hole punching (Cloudflare Workers + Durable Objects) alongside Tailscale. Zero media traffic passes through Cloudflare.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    if core.cloudflareSignaling != nil {
                        Button("Remove Signaling", role: .destructive) {
                            core.applyCloudflareSignaling(nil)
                            loadConfiguration()
                        }
                    }
                    Spacer()
                    Button("Save Signaling") {
                        if let signalingConfig {
                            core.applyCloudflareSignaling(signalingConfig)
                            loadConfiguration()
                        }
                    }
                    .disabled(signalingConfig == nil || signalingConfig == core.cloudflareSignaling)
                }
            }

            Section {
                DisclosureGroup("Self-Hosted Relay (Optional)", isExpanded: $showRelay) {
                    LabeledContent("Relay Configuration") { Text(core.relay == nil ? "Not Configured" : "Saved") }
                    TextField("Relay Address", text: $address, prompt: Text(verbatim: "192.0.2.10:4242"))
                    TextField("Relay Device ID", text: $relayID, prompt: Text("64 hexadecimal characters"))
                    Text("Use the same relay address and device ID on both Macs. Leave empty for direct-only connections.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        if core.relay != nil {
                            Button("Remove Relay", role: .destructive) { save(nil) }
                        }
                        Spacer()
                        Button("Save Relay") {
                            if let configuration { save(configuration) }
                        }
                        .disabled(configuration == nil || configuration == core.relay)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            loadConfiguration()
            showRelay = core.relay != nil
            if role.hosts { refreshPublicAddresses() }
        }
        .alert("Could Not Update Relay", isPresented: $showError) {
            Button("OK", role: .cancel) {}
        }
    }

    private func copyButton(_ value: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        } label: {
            Image(systemName: "doc.on.doc")
        }
        .buttonStyle(.borderless)
        .help(Text("Copy"))
    }

    private func refreshPublicAddresses() {
        publicIPv6 = PublicAddressProbe.localGlobalIPv6Addresses()
        probingPublicIP = true
        Task {
            let ipv4 = await PublicAddressProbe.probeIPv4()
            await MainActor.run {
                publicIPv4 = ipv4
                probingPublicIP = false
            }
        }
    }

    private func save(_ configuration: RelayConfiguration?) {
        if core.applyRelay(configuration) { loadConfiguration() } else { showError = true }
    }

    private func loadConfiguration() {
        address = core.relay?.address ?? ""
        relayID = core.relay?.id ?? ""
        signalingURL = core.cloudflareSignaling?.urlString ?? ""
        signalingToken = core.cloudflareSignaling?.token ?? ""
        portText = core.preferredHostPort.map(String.init) ?? ""
    }
}

struct ManualMacConnection: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var core: CoreSession
    @State var deviceID: String
    @State var address: String
    let reauthorize: RemoteDevice?

    private var peer: String? { NetworkAddresses.deviceID(deviceID) }
    private var shortPrefix: String? { core.cloudflareSignaling != nil ? NetworkAddresses.shortPairingPrefix(deviceID) : nil }
    private var endpoint: String? { NetworkAddresses.directEndpoint(address) }
    private var title: LocalizedStringKey { reauthorize == nil ? "Connect to a Mac" : "Pair Again" }
    private var action: LocalizedStringKey { reauthorize == nil ? "Connect" : "Pair Again" }
    private var addressIsBlank: Bool { address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var onlineWorkerHosts: [RemoteDevice] {
        guard reauthorize == nil, core.cloudflareSignaling != nil else { return [] }
        return core.cloudflarePresenceHosts.values
            .filter { $0.hostID != core.deviceID }
            .map { RemoteDevice(id: $0.hostID, name: $0.name.isEmpty ? core.displayName($0.hostID) : $0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private var ready: Bool {
        if let reauthorize {
            return (endpoint != nil || addressIsBlank) && core.canPairAgain(to: reauthorize.id, directAddress: endpoint)
        }
        guard core.connected == nil, core.connecting == nil, !core.disconnecting else { return false }
        if let peer, peer != core.deviceID {
            return endpoint != nil || (addressIsBlank && (core.relay != nil || core.cloudflareSignaling != nil))
        }
        if shortPrefix != nil, addressIsBlank {
            return true
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                if !onlineWorkerHosts.isEmpty {
                    Section("Online on Signaling Worker") {
                        ForEach(onlineWorkerHosts) { host in
                            let isPaired = core.paired.contains { $0.id == host.id }
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.name).font(.body.weight(.medium))
                                    if let code = NetworkAddresses.shortPairingCode(for: host.id) {
                                        Text(code).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button(isPaired ? "Connect" : "Pair") {
                                    dismiss()
                                    core.connectManually(to: host)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                    }
                }
                Section {
                    TextField(
                        core.cloudflareSignaling != nil && reauthorize == nil ? "Short Code or Device ID" : "Host Device ID",
                        text: $deviceID,
                        prompt: Text(core.cloudflareSignaling != nil && reauthorize == nil
                                     ? "A1B2-C3D4 or 64 hexadecimal characters"
                                     : "64 hexadecimal characters")
                    )
                    .disabled(reauthorize != nil)
                    TextField("Direct Address", text: $address, prompt: Text(verbatim: "home.example.com:4242"))
                    Group {
                        if reauthorize != nil {
                            Text("Enter the Host’s IPv4, [IPv6], or DDNS domain and UDP port, or leave blank to try a known route.")
                        } else if core.cloudflareSignaling != nil {
                            Text("Pick an online Mac above, or enter its 8-character Short Pairing Code (from Host Settings › Network) and leave Direct Address blank.")
                        } else {
                            Text("Find the device ID and UDP port on the Host in SRA › Settings › Network. Enter an IPv4, [IPv6], or DDNS domain with port.")
                        }
                    }.font(.callout).foregroundStyle(.secondary)
                } header: {
                    Text(title).font(.headline)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(action) {
                    guard ready else { return }
                    dismiss()
                    if let reauthorize {
                        core.pairAgain(to: reauthorize, directAddress: endpoint)
                    } else {
                        core.connectManuallyByIdentifier(deviceID, directAddress: endpoint)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!ready)
            }
            .padding()
        }
        .frame(width: 495, height: onlineWorkerHosts.isEmpty ? 280 : 380)
    }
}
