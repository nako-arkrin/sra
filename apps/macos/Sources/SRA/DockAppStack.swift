import AppKit
import Combine
import SwiftUI

struct DockAppInstances {
    private var owned: [UInt64: String] = [:]

    mutating func recordOwned(_ instance: UInt64, app: String) { owned[instance] = app }
    mutating func remove(_ instance: UInt64) { owned.removeValue(forKey: instance) }
    mutating func invalidate() { owned.removeAll() }

    mutating func record(_ surface: RemoteSurface) {
        guard let app = surface.app?.value, let instance = surface.instance?.value else { return }
        record(instance, app: app, canQuit: surface.canQuit == true)
    }

    mutating func record(_ instance: UInt64, app: String, canQuit: Bool) {
        if canQuit { recordOwned(instance, app: app) } else { remove(instance) }
    }

    func canQuit(_ instance: UInt64) -> Bool { owned[instance] != nil }

    func ownedInstances(for app: String) -> [UInt64] { owned.keys.filter { owned[$0] == app } }
    func quitTarget(for app: String) -> UInt64? { ownedInstances(for: app).max() }
}

struct DockStackLayout: Equatable {
    let appCount: Int
    var browseOnly = false

    static let panelWidth: CGFloat = 390
    static let padding: CGFloat = 14
    static let headerHeight: CGFloat = 20
    static let headerSpacing: CGFloat = 10
    static let gridInset: CGFloat = 3
    static let columnSpacing: CGFloat = 6
    static let rowSpacing: CGFloat = 8
    static let tileHeight: CGFloat = 76
    static let browseNoticeHeight: CGFloat = 16
    private static let minimumTileWidth: CGFloat = 76
    private static let maximumRows = 3

    static func columns(width: CGFloat) -> Int {
        let gridWidth = width - 2 * (padding + gridInset)
        return max(1, Int((gridWidth + columnSpacing) / (minimumTileWidth + columnSpacing)))
    }

    func size(available: CGSize) -> CGSize {
        let width = min(Self.panelWidth, available.width)
        let count = Self.columns(width: width)
        let rows = min(Self.maximumRows, (appCount + count - 1) / count)
        let body = rows == 0 ? 48 : CGFloat(rows) * Self.tileHeight + CGFloat(rows - 1) * Self.rowSpacing + 2 * Self.gridInset
        let notice = browseOnly ? Self.browseNoticeHeight + Self.headerSpacing : 0
        let height = 2 * Self.padding + Self.headerHeight + Self.headerSpacing + body + notice
        return CGSize(width: width, height: min(height, available.height))
    }
}

struct DockHostCatalog {
    let hosts: [RemoteDevice]
    let host: RemoteDevice?
    let apps: [RemoteApp]
    let canUseApps: Bool

    var layout: DockStackLayout { .init(appCount: apps.count, browseOnly: !canUseApps && !apps.isEmpty) }

    init(selection: String?, paired: [RemoteDevice], discovered: [RemoteDevice], current: RemoteDevice?,
         activeApps: [RemoteApp], disconnecting: Bool, library: RemoteAppLibrary) {
        var devices = Dictionary(uniqueKeysWithValues: paired.map { ($0.id, $0) })
        for device in discovered where devices[device.id] != nil { devices[device.id] = device }
        if let current, devices[current.id] == nil { devices[current.id] = current }
        let hosts = devices.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        let host = selection.flatMap { devices[$0] } ?? current.flatMap { devices[$0.id] } ?? hosts.first
        self.hosts = hosts
        self.host = host
        if let host {
            canUseApps = host.id == current?.id && !disconnecting && !activeApps.isEmpty
            apps = library.apps(for: host.id)
        } else {
            canUseApps = false
            apps = []
        }
    }
}

enum DockAppPlaceholder {
    private static let colors: [Color] = [.blue, .indigo, .teal, .orange, .pink, .purple]

    static func monogram(name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
    }

    static func tintIndex(id: String) -> Int {
        id.utf8.reduce(0) { ($0 * 31 + Int($1)) % colors.count }
    }

    static func tint(id: String) -> Color { colors[tintIndex(id: id)] }
}

enum DockStackPlacement {
    static func origin(size: CGSize, pointer: CGPoint, screen: CGRect, visible: CGRect, orientation: String?) -> CGPoint {
        let gap: CGFloat = 8
        let left = visible.minX - screen.minX
        let right = screen.maxX - visible.maxX
        let bottom = visible.minY - screen.minY
        let dockHasReservedSpace = max(left, right, bottom) > gap
        let onLeft = dockHasReservedSpace ? left > max(right, bottom) : orientation == "left"
        let onRight = dockHasReservedSpace ? right > max(left, bottom) : orientation == "right"
        let x: CGFloat
        let y: CGFloat
        if onLeft || onRight {
            x = onLeft ? visible.minX + gap : visible.maxX - size.width - gap
            let anchor = onLeft ? pointer.x <= visible.minX + 80 : pointer.x >= visible.maxX - 80
            y = (anchor ? pointer.y : visible.midY) - size.height / 2
        } else {
            let anchor = pointer.y <= visible.minY + 80
            x = (anchor ? pointer.x : visible.midX) - size.width / 2
            y = visible.minY + gap
        }
        return CGPoint(
            x: max(visible.minX, min(x, visible.maxX - size.width)),
            y: max(visible.minY, min(y, visible.maxY - size.height))
        )
    }
}

@MainActor
final class DockAppStack: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { orderOut(sender) }
    }

    private var panel: Panel?
    private var selectedHostID: String?
    private let core: CoreSession
    private var errorObservation: AnyCancellable?
    let openLauncher: () -> Void

    init(core: CoreSession, isLauncherVisible: @escaping () -> Bool, openLauncher: @escaping () -> Void) {
        self.core = core
        self.openLauncher = openLauncher
        super.init()
        errorObservation = core.$error
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.core.error != nil, !isLauncherVisible() else { return }
                self.dismiss()
                self.openLauncher()
            }
    }

    func toggle() {
        if panel?.isVisible == true {
            panel?.orderOut(nil)
            return
        }
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let panel = panel ?? makePanel()
        let columns = DockStackLayout.columns(width: min(DockStackLayout.panelWidth, screen.visibleFrame.width))
        panel.contentView = NSHostingView(rootView: DockAppGrid(core: core, selectedHostID: selectedHostID,
                                                               columns: columns, openLauncher: { [weak self] in
            self?.dismiss()
            self?.openLauncher()
        }, dismiss: { [weak self] in self?.dismiss() }, selectionChanged: { [weak self] selection in
            self?.selectedHostID = selection
        }, layoutChanged: { [weak self, weak panel] layout in
            guard let panel, panel.isVisible else { return }
            self?.place(panel, near: pointer, on: screen, layout: layout)
        }))
        place(panel, near: pointer, on: screen, layout: core.dockCatalog(selection: selectedHostID).layout)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() { panel?.orderOut(nil) }

    func windowDidResignKey(_ notification: Notification) {
        dismiss()
    }

    private func place(_ panel: Panel, near pointer: CGPoint, on screen: NSScreen, layout: DockStackLayout) {
        let visible = screen.visibleFrame
        let size = layout.size(available: visible.size)
        let position = DockStackPlacement.origin(size: size, pointer: pointer, screen: screen.frame, visible: visible,
                                                 orientation: UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation"))
        panel.setFrame(CGRect(origin: position, size: size), display: true)
    }

    private func makePanel() -> Panel {
        let panel = Panel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        panel.title = String(localized: "Shared Applications")
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .transient, .ignoresCycle]
        self.panel = panel
        return panel
    }
}

private struct DockAppGrid: View {
    @ObservedObject var core: CoreSession
    @State var selectedHostID: String?
    let columns: Int
    let openLauncher: () -> Void
    let dismiss: () -> Void
    let selectionChanged: (String?) -> Void
    let layoutChanged: (DockStackLayout) -> Void

    var body: some View {
        let catalog = core.dockCatalog(selection: selectedHostID)
        return VStack(alignment: .leading, spacing: DockStackLayout.headerSpacing) {
            HStack {
                Text("Shared Applications").font(.headline).accessibilityAddTraits(.isHeader)
                if let host = catalog.host {
                    if catalog.hosts.count > 1 {
                        Menu {
                            ForEach(catalog.hosts) { device in
                                Button {
                                    selectedHostID = device.id
                                } label: {
                                    if device.id == host.id {
                                        Label(device.name, systemImage: "checkmark")
                                    } else {
                                        Text(device.name)
                                    }
                                }
                            }
                        } label: {
                            Text(host.name).lineLimit(1)
                        }
                        .menuStyle(.borderlessButton)
                        .frame(maxWidth: 154, alignment: .leading)
                        .accessibilityLabel(Text("Choose a Mac"))
                        .accessibilityValue(Text(host.name))
                    } else {
                        Text(host.name).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Button("Open SRA", action: openLauncher)
                    .buttonStyle(.borderless)
            }
            .frame(height: DockStackLayout.headerHeight)
            if catalog.apps.isEmpty {
                Group {
                    if let host = catalog.host {
                        if core.connecting == host.id {
                            ProgressView("Loading Shared Applications")
                        } else {
                            Text(core.isCatalogAvailable(host.id) ? "No Shared Applications" : "App List Unavailable")
                                .foregroundStyle(.secondary)
                        }
                    } else if core.connecting != nil {
                        ProgressView("Loading Shared Applications")
                    } else {
                        Text("Choose a Mac").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !catalog.canUseApps {
                    Text("Browse only. Connect in SRA to use these apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(height: DockStackLayout.browseNoticeHeight)
                }
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DockStackLayout.columnSpacing), count: columns),
                              spacing: DockStackLayout.rowSpacing) {
                        ForEach(catalog.apps, id: \.libraryID) { app in
                            if catalog.canUseApps {
                                appTile(app)
                            } else {
                                tileLabel(app)
                            }
                        }
                    }
                    .padding(DockStackLayout.gridInset)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(catalog.host?.id)
            }
        }
        .padding(DockStackLayout.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .onChange(of: selectedHostID) { _, selection in selectionChanged(selection) }
        .onChange(of: catalog.layout) { _, layout in layoutChanged(layout) }
    }

    private func appTile(_ app: RemoteApp) -> some View {
        Button {
            core.launch(app)
            dismiss()
        } label: {
            tileLabel(app)
        }
        .buttonStyle(.plain)
        .help(app.name)
        .contextMenu {
            Button("Keep in Background") {
                core.keepDockAppInBackground(app)
                dismiss()
            }
            .disabled(!core.canKeepDockAppInBackground(app))
            if core.canQuitDockApp(app) {
                Button("Quit Gracefully") {
                    core.quitDockApp(app)
                    dismiss()
                }
            }
        }
    }

    private func tileLabel(_ app: RemoteApp) -> some View {
        VStack(spacing: 4) {
            Group {
                if let data = app.icon, let icon = NSImage(data: data) {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Text(DockAppPlaceholder.monogram(name: app.name))
                        .font(.system(size: 23, weight: .semibold, design: .rounded))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DockAppPlaceholder.tint(id: app.id).opacity(0.22),
                                    in: RoundedRectangle(cornerRadius: 11))
                }
            }
            .frame(width: 48, height: 48)
            .accessibilityHidden(true)
            Text(app.name).font(.caption).lineLimit(1).frame(height: 16)
        }
        .frame(maxWidth: .infinity)
        .padding(4)
        .frame(height: DockStackLayout.tileHeight)
        .contentShape(Rectangle())
    }
}
