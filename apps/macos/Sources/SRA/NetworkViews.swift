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
                Text("SRA tries available local, direct, and Tailscale addresses in parallel and uses the first connection that verifies the host's identity. Macs actively sharing on Tailscale can be discovered without a relay. If direct connections fail, paired Macs can try UDP hole punching through a configured self-hosted relay before using relay forwarding.")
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
    let reauthorize: RemoteDevice?

    private var peer: String? { NetworkAddresses.deviceID(deviceID) }
    private var endpoint: String? { NetworkAddresses.numericEndpoint(address) }
    private var title: LocalizedStringKey { reauthorize == nil ? "Connect to a Mac" : "Pair Again" }
    private var action: LocalizedStringKey { reauthorize == nil ? "Connect" : "Pair Again" }
    private var addressIsBlank: Bool { address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var ready: Bool {
        if let reauthorize {
            return (endpoint != nil || addressIsBlank) && core.canPairAgain(to: reauthorize.id, directAddress: endpoint)
        }
        return peer != nil && peer != core.deviceID && core.connected == nil && core.connecting == nil
            && !core.disconnecting && (endpoint != nil || (addressIsBlank && core.relay != nil))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Host Device ID", text: $deviceID, prompt: Text("64 hexadecimal characters"))
                        .disabled(reauthorize != nil)
                    TextField("Direct Address", text: $address, prompt: Text(verbatim: "192.0.2.20:4242"))
                    Group {
                        if reauthorize != nil {
                            Text("Enter the Host’s current numeric IP address and port, or leave the address blank to try a known route.")
                        } else {
                            Text("Find the device ID and current UDP port on the Host in SRA › Settings › Network. Enter a reachable numeric IP address and port, or leave the address blank to use a configured relay.")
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
                    guard ready, let peer else { return }
                    dismiss()
                    if let reauthorize {
                        core.pairAgain(to: reauthorize, directAddress: endpoint)
                    } else {
                        core.connectManually(to: peer, directAddress: endpoint)
                    }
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
