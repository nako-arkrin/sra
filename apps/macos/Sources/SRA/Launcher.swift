import AppKit
import SwiftUI

struct Launcher: View {
    @ObservedObject var model: AppModel
    let role: DeviceRole
    @State private var selection: String? = ""
    @State private var query = ""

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
                    ForEach(model.devices) { device in
                        Label(device.name, systemImage: "desktopcomputer")
                            .tag(device.id)
                    }
                    if model.devices.isEmpty {
                        Text("No Macs found").foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 260)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Image(systemName: role.icon).foregroundStyle(Color.accentColor)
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
                    Text("Open apps shared by another Mac.").foregroundStyle(.secondary)
                }
                .padding(24)

                if !role.connects {
                    empty("This Mac is a Host", icon: "macmini",
                          detail: "To open apps from another Mac, change this Mac’s role in Settings.")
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
            .searchable(text: $query, placement: .toolbar, prompt: "Search Applications")
        }
    }

    private func empty(_ title: LocalizedStringKey, icon: String, detail: LocalizedStringKey) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(detail)
        }
    }
}
