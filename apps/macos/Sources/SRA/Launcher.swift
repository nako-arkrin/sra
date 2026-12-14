import AppKit
import SwiftUI

extension FocusedValues {
    @Entry var findApplications: (() -> Void)?
}

struct Launcher: View {
    @ObservedObject var model: AppModel
    @ObservedObject var core: CoreSession
    let role: DeviceRole
    @State private var selection: String? = ""
    @State private var query = ""
    @State private var searchFocusRequest = 0

    private var apps: [RemoteApp] {
        model.applications.filter { app in
            (selection?.isEmpty != false || app.device.id == selection) &&
            (query.isEmpty || app.name.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Library") {
                    Label("All Applications", systemImage: "square.grid.2x2").tag("")
                }
                Section("Nearby Macs") {
                    ForEach(core.devices) { device in
                        Label(device.name, systemImage: core.connected == device.id ? "desktopcomputer.and.arrow.down" : "desktopcomputer")
                            .tag(device.id)
                    }
                    if core.devices.isEmpty {
                        Text("No Macs found").foregroundStyle(.secondary)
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
                        Image(systemName: "gearshape")
                            .accessibilityLabel("Settings")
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
                    Text("Open apps shared by another Mac.").foregroundStyle(.secondary)
                }
                .padding(24)

                if let active = core.connected ?? core.connecting {
                    HStack {
                        if let device = (core.devices + core.paired).first(where: { $0.id == active }) {
                            Text(core.connected == nil ? "Connecting to \(device.name)…" : "Connected to \(device.name)")
                        }
                        Spacer()
                        Button("Disconnect") { core.disconnect() }
                            .disabled(core.disconnecting)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }

                if !role.connects {
                    empty("This Mac is a Host", icon: "macmini",
                          detail: "To open apps from another Mac, change this Mac’s role in Settings.")
                } else if let device = core.devices.first(where: { $0.id == selection }),
                          core.connected != device.id {
                    let trusted = core.paired.contains(device)
                    ContentUnavailableView {
                        Text(device.name).accessibilityAddTraits(.isHeader)
                    } description: {
                        if !trusted { Text("Compare the six-digit code on both Macs to pair them.") }
                    } actions: {
                        Button(trusted ? "Connect" : "Pair") { core.pair(device) }
                            .buttonStyle(.borderedProminent)
                    }
                } else if apps.isEmpty {
                    if !query.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        empty("No Shared Applications", icon: "macwindow.on.rectangle",
                              detail: "Pair with a nearby Mac to see its shared applications here.")
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14)], spacing: 14) {
                            ForEach(apps) { app in
                                VStack(spacing: 8) {
                                    if let data = app.icon, let image = NSImage(data: data) {
                                        Image(nsImage: image).resizable().scaledToFit()
                                            .frame(width: 48, height: 48)
                                    } else {
                                        Image(systemName: "app").font(.system(size: 40))
                                            .frame(width: 48, height: 48)
                                    }
                                    Text(app.name).font(.headline)
                                    Text(app.device.name).font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(14)
                                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        .padding(.horizontal, 24)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    AppSearchField(query: $query, prompt: "Search Applications", focusRequest: searchFocusRequest)
                        .frame(width: 210, height: 25)
                }
            }
        }
        .focusedSceneValue(\.findApplications, { searchFocusRequest += 1 })
        .sheet(item: Binding(get: { core.prompt }, set: { value in
            if value == nil { core.answer(false) }
        })) { prompt in
            VStack(spacing: 15) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text("Pair with \(prompt.device)").font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Verify that the same code appears on both Macs before continuing.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text(prompt.code)
                    .font(.system(size: 40, weight: .medium, design: .monospaced))
                    .tracking(5)
                    .privacySensitive()
                HStack {
                    Button("Cancel", role: .cancel) { core.answer(false) }
                        .keyboardShortcut(.cancelAction)
                    Button(prompt.host ? "Approve Pairing" : "Codes Match") { core.answer(true) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .frame(width: 390)
            .padding(30)
            .interactiveDismissDisabled()
        }
        .alert("Connection Issue", isPresented: Binding(get: { core.error != nil }, set: { presented in
            if !presented { core.error = nil }
        })) {
            Button("OK") { core.error = nil }
        } message: {
            Text(core.error ?? "")
        }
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
    }
}
