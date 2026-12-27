import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct FindApplicationsKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var findApplications: (() -> Void)? {
        get { self[FindApplicationsKey.self] }
        set { self[FindApplicationsKey.self] = newValue }
    }
}

struct Launcher: View {
    private struct ConnectionTarget: Identifiable {
        var id = ""
        var reauthorize: RemoteDevice?
    }

    @ObservedObject var model: AppModel
    @ObservedObject var core: CoreSession
    @ObservedObject var permissions: Permissions
    let role: DeviceRole
    let sharingPaused: Bool
    @Binding var showReadiness: Bool
    @State private var selection: String? = ""
    @State private var hoveredApp: RemoteApp.LibraryID?
    @State private var query = ""
    @State private var searchVisible = false
    @State private var connectionTarget: ConnectionTarget?

    private var pairedAway: [RemoteDevice] {
        let listed = Set(libraryDevices.map(\.id) + core.devices.map(\.id))
        return core.paired.filter { !listed.contains($0.id) }
    }

    private var canConnect: Bool { core.connected == nil && core.connecting == nil && !core.disconnecting }

    private var selectedPeer: String? { selection?.isEmpty == false ? selection : nil }

    private var libraryDevices: [RemoteDevice] {
        var devices = Dictionary(uniqueKeysWithValues: core.library.devices.map { ($0.id, $0) })
        for device in core.devices where core.paired.contains(where: { $0.id == device.id }) {
            devices[device.id] = device
        }
        for device in core.paired where devices[device.id] == nil && core.tailscaleAddresses.endpoints[device.id] != nil {
            devices[device.id] = device
        }
        if let id = core.connected, devices[id] == nil {
            devices[id] = core.paired.first { $0.id == id }
        }
        return devices.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private var unpairedDevices: [RemoteDevice] {
        core.devices.filter { device in !core.paired.contains { $0.id == device.id } }
    }

    private var apps: [RemoteApp] {
        core.library.apps(for: selectedPeer, matching: query)
    }

    var body: some View {
        Group {
            if role.connects { clientLauncher } else { hostStatus }
        }
        .sheet(item: Binding(get: { core.prompt }, set: { value in
            if value == nil { core.cancelPairing() }
        })) { prompt in
            pairingSheet(prompt)
        }
        .alert("Connection Issue", isPresented: Binding(get: { core.error != nil }, set: { presented in
            if !presented { core.error = nil }
        })) {
            Button("OK") { core.error = nil }
        } message: {
            Text(core.error ?? "")
        }
        .sheet(item: $connectionTarget) { target in
            ManualMacConnection(core: core, deviceID: target.id, address: core.directAddresses[target.id] ?? "",
                                reauthorize: target.reauthorize)
        }
        .sheet(isPresented: $showReadiness) {
            VStack(alignment: .trailing) {
                readinessSummary
                Button("Done") { showReadiness = false }
                    .keyboardShortcut(.defaultAction)
                    .padding([.bottom, .trailing])
            }
            .frame(width: 510, height: 480)
        }
        .sheet(item: Binding(
            get: { core.pendingOpenFileURL.map(PendingOpenFile.init) },
            set: { value in if value == nil { core.pendingOpenFileURL = nil } }
        )) { item in
            openFileSheet(item.url)
        }
    }

    private var hostStatus: some View {
        readinessSummary
    }

    private var readinessSummary: some View {
        Form {
            Section {
                LabeledContent("Screen Recording") {
                    Text(role.hosts ? (permissions.screen ? "Allowed" : "Not granted") : "Not needed for this role")
                }
                LabeledContent("Accessibility") {
                    Text(role.hosts ? (permissions.accessibility ? "Allowed" : "Not granted") : "Not needed for this role")
                }
                LabeledContent("Local Network") { Text(permissions.networkLabel) }
            } header: {
                Text("Setup Summary").font(.title2).accessibilityAddTraits(.isHeader)
            }
            if role.hosts {
                Section("Sharing Status") {
                    LabeledContent("Status") { Text(sharingPaused ? "Sharing Stopped" : core.hosting ? "Sharing service running" : "Offline") }
                    if core.hosting && !sharingPaused {
                        LabeledContent("Remote Session") {
                            if let peer = core.hostPeers.first {
                                Text("Connected: \(peer.name)").foregroundStyle(.green)
                            } else {
                                Text("No connected devices").foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let id = core.deviceID, let shortCode = NetworkAddresses.shortPairingCode(for: id) {
                        LabeledContent("Short Pairing Code") {
                            Text(shortCode).font(.body.monospaced().bold()).textSelection(.enabled)
                        }
                    }
                    if core.cloudflareSignaling != nil {
                        LabeledContent("Cloudflare Signaling") {
                            switch core.hostSignalingState {
                            case .connected:
                                Text("Connected").foregroundStyle(.green)
                            case .connecting:
                                Text("Connecting…").foregroundStyle(.secondary)
                            case .failed(let message):
                                Text(message).foregroundStyle(.orange)
                            case .off:
                                Text("Idle").foregroundStyle(.secondary)
                            }
                        }
                    }
                    LabeledContent("Share") { Text(model.sharing.title) }
                    LabeledContent("Shared Apps") {
                        Text(model.installed.filter { model.policy.shares($0.id) }.count, format: .number)
                    }
                }
            }
            Section("Paired Devices") {
                if core.pairedClients.isEmpty { Text("No paired devices").foregroundStyle(.secondary) }
                ForEach(core.pairedClients) { device in
                    Label(device.name, systemImage: "desktopcomputer")
                }
            }
            HStack {
                Button("Check Local Network", action: permissions.checkNetwork)
                SettingsLink { Label("Settings", systemImage: "gearshape") }
            }
        }
        .formStyle(.grouped)
        .onAppear { permissions.refresh() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in permissions.refresh() }
    }

    private var clientLauncher: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Library") {
                    Label("All Applications", systemImage: "square.grid.2x2").tag("")
                }
                if !libraryDevices.isEmpty {
                    Section("Paired Macs") {
                        ForEach(libraryDevices) { device in
                            Label(device.name, systemImage: core.connected == device.id ? "desktopcomputer.and.arrow.down" : "desktopcomputer")
                                .tag(device.id)
                        }
                    }
                }
                if !unpairedDevices.isEmpty {
                    Section("Nearby Macs") {
                        ForEach(unpairedDevices) { device in
                            Label(device.name, systemImage: "desktopcomputer").tag(device.id)
                        }
                    }
                }
                if !pairedAway.isEmpty {
                    Section("Paired Devices") {
                        ForEach(pairedAway) { device in
                            Label(device.name, systemImage: "desktopcomputer")
                                .tag(device.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 260)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Image(systemName: role.icon).foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(role.title).font(.callout)
                    Spacer()
                    SettingsLink {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .buttonStyle(.borderless)
                }
                .padding(12)
            }
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Applications").font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("Browse apps shared by your paired Macs.").foregroundStyle(.secondary)
                }
                .padding(24)
                .toolbar {
                    if let desktopApp = core.activeRemoteDesktopApp, allowsAppCards(for: desktopApp.device.id) {
                        ToolbarItem {
                            Button { core.launch(desktopApp) } label: {
                                Label("Remote Desktop", systemImage: "display")
                            }
                        }
                    }
                    if CoreSession.experimentalRemoteWindows && core.connected != nil &&
                       !core.activeApplications.filter({ !$0.isRemoteDesktop }).isEmpty {
                        ToolbarItem {
                            Button { pickFileForRemoteApp() } label: {
                                Label("Open File…", systemImage: "doc.badge.arrow.up")
                            }
                        }
                    }
                    ToolbarItem {
                        Button { connectionTarget = ConnectionTarget() } label: {
                            Label("Connect to Mac…", systemImage: "plus")
                        }
                        .disabled(!canConnect)
                    }
                    ToolbarItem {
                        Button { showReadiness = true } label: {
                            Label("Setup Summary", systemImage: "checklist")
                        }
                    }
                }

                if let active = core.connected ?? core.connecting {
                    let name = core.displayName(active)
                    HStack {
                        if core.reconnecting {
                            Text("Reconnecting to \(name)…")
                        } else {
                            Text(core.connected == nil ? "Connecting to \(name)…" : "Connected to \(name)")
                        }
                        if let route = core.connectionRoute {
                            Label(route.title, systemImage: route.icon)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        SharedDriveButton(drive: core.sharedDrive).disabled(core.reconnecting || core.disconnecting)
                        Button("Disconnect") { core.disconnect() }
                            .disabled(core.disconnecting)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }

                if core.connected != nil, CoreSession.experimentalRemoteWindows || core.stageLatency != nil {
                    LatencyStatus(latency: core.stageLatency, showOverlay: $core.showLatencyOverlay,
                                  overlayAvailable: CoreSession.experimentalRemoteWindows)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 12)
                }

                if core.remoteInputPaused {
                    Label("The Host is in use locally. Remote input is paused.", systemImage: "pause.circle")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 12)
                }

                if let status = core.fileTransferStatus {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(status).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }

                if let peer = selectedPeer, let device = core.paired.first(where: { $0.id == peer }) {
                    let allowsLocalNetwork = permissions.network != .blocked
                    HStack {
                        if let address = core.lastEndpoints[peer] {
                            LabeledContent("Last Connected Address") {
                                Text(address).monospacedDigit().textSelection(.enabled)
                            }
                        }
                        Spacer()
                        Button {
                            core.refreshConnection(to: device, network: permissions.network) { completion in
                                permissions.checkNetwork(onResult: completion)
                            }
                        } label: {
                            Label("Refresh Connection", systemImage: "arrow.clockwise")
                        }
                        .disabled(!core.canRefreshConnection(to: peer, allowsLocalNetwork: allowsLocalNetwork))
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }
                if let peer = selectedPeer, let device = core.paired.first(where: { $0.id == peer }), core.connected != peer {
                    HStack {
                        Button("Connect with Address…") { connectionTarget = ConnectionTarget(id: peer) }
                            .disabled(!canConnect)
                        Button("Pair Again") {
                            connectionTarget = ConnectionTarget(id: peer, reauthorize: device)
                        }
                        .disabled(!canConnect)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }
                if let peer = selectedPeer, core.paired.contains(where: { $0.id == peer }),
                   let address = core.tailscaleAddresses.endpoints[peer] {
                    LabeledContent("Tailscale Address") {
                        Text(address).monospacedDigit().textSelection(.enabled)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }

                if let device = unpairedDevices.first(where: { $0.id == selectedPeer }),
                   permissions.network != .blocked || core.hasManualRoute(to: device.id, allowsLocalNetwork: false) {
                    ContentUnavailableView {
                        Text(device.name).accessibilityAddTraits(.isHeader)
                    } description: {
                        Text("Compare the six-digit code on both Macs to pair them.")
                    } actions: {
                        Button("Pair") {
                            core.connectManually(to: device, allowsLocalNetwork: permissions.network != .blocked)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if permissions.network == .blocked && core.cloudflareSignaling == nil && core.library.isEmpty {
                    discoveryState("Local Network Access Is Blocked", icon: "network.slash",
                                   detail: "Allow SRA in System Settings › Privacy & Security › Local Network, then check again.")
                } else if permissions.network == .blocked && core.cloudflareSignaling == nil && core.connected == nil && core.connecting == nil && core.library.apps(for: selectedPeer).isEmpty {
                    discoveryState("Local Network Access Is Blocked", icon: "network.slash",
                                   detail: "Allow SRA in System Settings › Privacy & Security › Local Network, then check again.")
                } else if apps.isEmpty {
                    if !core.library.apps(for: selectedPeer).isEmpty {
                        empty("No matching applications", icon: "magnifyingglass",
                              detail: "Try another search.")
                    } else if let peer = selectedPeer, core.catalogRequests[peer] != nil || core.connecting == peer {
                        ProgressView("Loading Shared Applications")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let peer = selectedPeer, !core.isCatalogAvailable(peer) {
                        empty("Mac Unavailable", icon: "desktopcomputer",
                              detail: "Apps will appear once SRA can reach this Mac.")
                    } else if core.devices.isEmpty && core.connected == nil && libraryDevices.isEmpty {
                        discoveryState("No Macs found", icon: "desktopcomputer",
                                       detail: "Make sure the other Mac is sharing. To connect across networks, choose Connect to Mac in the toolbar.")
                    } else if core.paired.isEmpty {
                        ContentUnavailableView {
                            Label("Available Macs Found", systemImage: "desktopcomputer")
                                .accessibilityAddTraits(.isHeader)
                        } description: {
                            Text("Choose a Mac below to compare the six-digit verification code and pair.")
                        } actions: {
                            VStack(spacing: 8) {
                                ForEach(unpairedDevices) { device in
                                    Button("Pair with \(device.name)") {
                                        selection = device.id
                                        core.connectManually(to: device, allowsLocalNetwork: permissions.network != .blocked)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(!canConnect)
                                }
                            }
                        }
                        .frame(maxWidth: 430)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        empty("No Shared Applications", icon: "macwindow.on.rectangle",
                              detail: "No apps are available from the paired Macs in this view.")
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 16) {
                            ForEach(apps, id: \.libraryID) { app in
                                if core.canUseRemoteApp(app) && allowsAppCards(for: app.device.id) {
                                    Button { core.launch(app) } label: { applicationIcon(app, enabled: true) }
                                        .buttonStyle(.plain)
                                        .onHover { inside in
                                            if inside { hoveredApp = app.libraryID }
                                            else if hoveredApp == app.libraryID { hoveredApp = nil }
                                        }
                                        .contextMenu {
                                            if app.isRemoteDesktop {
                                                Button("Open Remote Desktop") {
                                                    core.launch(app)
                                                }
                                            } else {
                                                Button("Open File with \(app.name)…") {
                                                    pickFile(for: app)
                                                }
                                                .disabled(!core.filesAllowed)
                                            }
                                        }
                                        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                                            guard !app.isRemoteDesktop else { return false }
                                            return handleDrop(providers: providers, onto: app)
                                        }
                                } else {
                                    applicationIcon(app, enabled: false)
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .searchable(text: $query, isPresented: $searchVisible, placement: .toolbar, prompt: "Search Applications")
        }
        .focusedSceneValue(\.findApplications, { searchVisible = true })
    }

    private func allowsAppCards(for peer: String) -> Bool {
        permissions.network.allowsAppCards(on: core.connected == peer ? core.connectionRoute : nil)
    }

    private func applicationIcon(_ app: RemoteApp, enabled: Bool) -> some View {
        let hovered = enabled && hoveredApp == app.libraryID
        return VStack(spacing: 3) {
            Group {
                if let data = app.icon, let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(for: .applicationBundle)).resizable().scaledToFit()
                }
            }
            .frame(width: 64, height: 64)
            .grayscale(enabled ? 0 : 1)
            .padding(5)
            .background(Color.primary.opacity(hovered ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
            Text(app.name)
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .lineLimit(2, reservesSpace: true)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity)
        .opacity(enabled ? 1 : 0.48)
        .contentShape(Rectangle())
        .help(Text(verbatim: app.name + " · " + app.device.name))
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(verbatim: app.device.name))
        .disabled(!enabled)
    }

    private func pairingSheet(_ prompt: PairingPrompt) -> some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            pairingContent(prompt, seconds: prompt.secondsRemaining())
        }
    }

    private func pairingContent(_ prompt: PairingPrompt, seconds: Int) -> some View {
        VStack(spacing: 15) {
            Image(systemName: "lock.shield")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Pair with \(prompt.device)").font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            let instructions: LocalizedStringKey = prompt.host
                ? "Verify that the same code appears on both Macs before continuing."
                : "Check the code and approve pairing on the remote Mac."
            Text(instructions)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(prompt.code)
                .font(.system(size: 40, weight: .medium, design: .monospaced))
                .tracking(5)
                .privacySensitive()
            Text("Code expires in \(seconds) s")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            HStack {
                Button("Cancel", role: .cancel) { core.cancelPairing() }
                    .keyboardShortcut(.cancelAction)
                if prompt.host {
                    Button("Approve Pairing") { core.answer(true) }
                        .buttonStyle(.borderedProminent)
                        .disabled(seconds == 0)
                }
            }
        }
        .frame(width: 390)
        .padding(30)
        .interactiveDismissDisabled()
    }

    private func discoveryState(_ title: LocalizedStringKey, icon: String, detail: LocalizedStringKey) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: icon).accessibilityAddTraits(.isHeader)
        } description: {
            Text(detail)
        } actions: {
            Button("Check Local Network", action: permissions.checkNetwork)
            if #available(macOS 15, *), permissions.network == .blocked {
                Button("Open System Settings") { permissions.open("LocalNetwork") }
            }
        }
        .frame(maxWidth: 430)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private struct PendingOpenFile: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private func pickFileForRemoteApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url {
            core.pendingOpenFileURL = url
        }
    }

    private func pickFile(for app: RemoteApp) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Open")
        if panel.runModal() == .OK {
            for url in panel.urls {
                core.openFile(url, with: app)
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider], onto app: RemoteApp) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        for provider in matching {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    url = item as? URL
                }
                guard let url else { return }
                Task { @MainActor in
                    core.openFile(url, with: app)
                }
            }
        }
        return true
    }

    private func openFileSheet(_ url: URL) -> some View {
        let groups = RemoteApp.partitionApps(for: url, from: core.activeApplications)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open with Remote App").font(.title3.bold())
                    Text(url.lastPathComponent).foregroundStyle(.secondary)
                }
            }

            if !core.filesAllowed {
                Label(
                    "File sharing is turned off for this device on the Host. Enable it in Host Settings › Sharing.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            if core.activeApplications.isEmpty {
                Text("Connect to a Host Mac to choose a remote application.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                List {
                    if !groups.recommended.isEmpty {
                        Section("Recommended Apps") {
                            ForEach(groups.recommended) { app in
                                remoteAppPickerRow(app, url: url)
                            }
                        }
                    }
                    if !groups.other.isEmpty {
                        Section(groups.recommended.isEmpty ? "Shared Apps" : "Other Shared Apps") {
                            ForEach(groups.other) { app in
                                remoteAppPickerRow(app, url: url)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .frame(minHeight: 200, maxHeight: 300)
            }

            HStack {
                Spacer()
                Button("Cancel") { core.pendingOpenFileURL = nil }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func remoteAppPickerRow(_ app: RemoteApp, url: URL) -> some View {
        Button {
            core.pendingOpenFileURL = nil
            core.openFile(url, with: app)
        } label: {
            HStack(spacing: 10) {
                if let data = app.icon, let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 24, height: 24)
                } else {
                    Image(systemName: "app").frame(width: 24, height: 24)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                    Text(app.device.name).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!core.filesAllowed)
    }

    private func empty(_ title: LocalizedStringKey, icon: String, detail: LocalizedStringKey) -> some View {
        ContentUnavailableView {
            Label {
                Text(title).accessibilityAddTraits(.isHeader)
            } icon: {
                Image(systemName: icon).accessibilityHidden(true)
            }
        } description: {
            Text(detail)
        }
        .frame(maxWidth: 430)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LatencyStatus: View {
    let latency: StageLatency?
    @Binding var showOverlay: Bool
    var overlayAvailable = true

    var body: some View {
        HStack {
            if let latency {
                Text(latency.summary())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if overlayAvailable {
                Toggle("Show Window Latency Overlay", isOn: $showOverlay)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
    }
}
