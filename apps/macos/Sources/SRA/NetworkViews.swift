import SwiftUI

extension ConnectionRoute {
    var title: LocalizedStringKey {
        switch self {
        case .lan: "Local Network"
        case .direct: "Direct Connection"
        case .relay: "Self-Hosted Relay"
        }
    }

    var icon: String {
        switch self {
        case .lan: "wifi"
        case .direct: "arrow.left.arrow.right"
        case .relay: "server.rack"
        }
    }
}

struct NetworkSettings: View {
    @ObservedObject var core: CoreSession
    let role: DeviceRole
    @State private var address = ""
    @State private var relayID = ""
    @State private var showError = false

    private var configuration: RelayConfiguration? { RelayConfiguration(address: address, id: relayID) }

    var body: some View {
        Form {
            Section("Connection") {
                LabeledContent("Connection Priority") { Text("Direct First") }
                LabeledContent("Current Route") {
                    if let route = core.connectionRoute {
                        Label(route.title, systemImage: route.icon)
                    } else if core.reconnecting {
                        Text("Reconnecting…")
                    } else if core.connecting != nil {
                        Text("Connecting…")
                    } else {
                        Text(core.connected == nil ? "Not Connected" : "Unknown")
                    }
                }
                Text("SRA tries the local network, then the Mac’s direct address if supplied, then your relay if configured.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let id = core.deviceID {
                Section("This Mac") {
                    LabeledContent("Device ID") {
                        Text(id)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    if role.hosts, let port = core.hostPort {
                        LabeledContent("Current UDP Port") { Text(String(port)) }
                    }
                }
            }

            Section("Self-Hosted Relay") {
                LabeledContent("Relay Configuration") { Text(core.relay == nil ? "Not Configured" : "Saved") }
                TextField("Relay Address", text: $address, prompt: Text(verbatim: "192.0.2.10:4242"))
                TextField("Relay Device ID", text: $relayID, prompt: Text("64 hexadecimal characters"))
                Text("Use the same relay address and device ID on both Macs. The relay is optional and does not replace pairing.")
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
                Text("Saving does not confirm that the relay is reachable. Relay changes keep direct connections open and apply to new outgoing connections.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if role.hosts && role.connects && core.hosting && core.relay != nil {
                    Text("While this Mac is sharing with a relay configured, connect to other Macs manually.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loadConfiguration() }
        .alert("Could Not Update Relay", isPresented: $showError) {
            Button("OK", role: .cancel) {}
        }
    }

    private func save(_ configuration: RelayConfiguration?) {
        if core.applyRelay(configuration) { loadConfiguration() } else { showError = true }
    }

    private func loadConfiguration() {
        address = core.relay?.address ?? ""
        relayID = core.relay?.id ?? ""
    }
}

struct ManualMacConnection: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var core: CoreSession
    @State var deviceID: String
    @State var address: String

    private var peer: String? { NetworkAddresses.deviceID(deviceID) }
    private var endpoint: String? { NetworkAddresses.numericEndpoint(address) }
    private var ready: Bool {
        peer != nil && peer != core.deviceID && core.connected == nil && core.connecting == nil
            && !core.disconnecting && (endpoint != nil || (address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && core.relay != nil))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Host Device ID", text: $deviceID, prompt: Text("64 hexadecimal characters"))
                    TextField("Direct Address", text: $address, prompt: Text(verbatim: "192.0.2.20:4242"))
                    Text("Find the device ID and current UDP port on the Host in SRA › Settings › Network. Enter a reachable numeric IP address and port, or leave the address blank to use a configured relay.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Connect to a Mac").font(.headline)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") {
                    guard ready, let peer else { return }
                    dismiss()
                    core.connectManually(to: peer, directAddress: endpoint)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!ready)
            }
            .padding()
        }
        .frame(width: 495, height: 270)
    }
}
