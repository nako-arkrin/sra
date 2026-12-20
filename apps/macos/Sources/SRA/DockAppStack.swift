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
    func appID(for instance: UInt64) -> String? { owned[instance] }

    func ownedInstances(for app: String) -> [UInt64] { owned.keys.filter { owned[$0] == app } }
    func quitTarget(for app: String) -> UInt64? { ownedInstances(for: app).max() }
}

struct DockStackLayout: Equatable {
    let appCount: Int
    var browseOnly = false
    var hasBottomArrow = false

    static let panelWidth: CGFloat = 556
    static let padding: CGFloat = 18
    static let headerHeight: CGFloat = 22
    static let headerSpacing: CGFloat = 12
    static let gridInset: CGFloat = 4
    static let columnSpacing: CGFloat = 8
    static let rowSpacing: CGFloat = 10
    static let tileHeight: CGFloat = 84
    static let browseNoticeHeight: CGFloat = 16
    static let arrowHeight: CGFloat = 8
    static let arrowWidth: CGFloat = 18
    static let cornerRadius: CGFloat = 22
    private static let minimumTileWidth: CGFloat = 78
    private static let maximumRows = 4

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
        let arrow = hasBottomArrow ? Self.arrowHeight : 0
        let height = 2 * Self.padding + Self.headerHeight + Self.headerSpacing + body + notice + arrow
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
    static func isBottomDock(screen: CGRect, visible: CGRect, orientation: String?) -> Bool {
        let gap: CGFloat = 8
        let left = visible.minX - screen.minX
        let right = screen.maxX - visible.maxX
        let bottom = visible.minY - screen.minY
        let dockHasReservedSpace = max(left, right, bottom) > gap
        let onLeft = dockHasReservedSpace ? left > max(right, bottom) : orientation == "left"
        let onRight = dockHasReservedSpace ? right > max(left, bottom) : orientation == "right"
        return !onLeft && !onRight
    }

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
private final class DockStackAnchorState: ObservableObject {
    @Published var arrowX: CGFloat?
}

@MainActor
final class DockAppStack: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { orderOut(sender) }
    }

    private var panel: Panel?
    private var selectedHostID: String?
    private let anchorState = DockStackAnchorState()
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
        panel.contentView = NSHostingView(rootView: DockAppGrid(core: core, anchorState: anchorState,
                                                               selectedHostID: selectedHostID,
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
        let orientation = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation")
        let bottomDock = DockStackPlacement.isBottomDock(screen: screen.frame, visible: visible, orientation: orientation)
        let anchoredToPointer = bottomDock && pointer.y <= visible.minY + 80
        var resolvedLayout = layout
        resolvedLayout.hasBottomArrow = bottomDock
        let size = resolvedLayout.size(available: visible.size)
        let position = DockStackPlacement.origin(size: size, pointer: pointer, screen: screen.frame, visible: visible,
                                                 orientation: orientation)
        anchorState.arrowX = bottomDock ? (anchoredToPointer ? pointer.x - position.x : size.width / 2) : nil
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

private struct DockStackBubbleShape: InsettableShape {
    var cornerRadius: CGFloat
    var arrowX: CGFloat?
    var arrowWidth: CGFloat = DockStackLayout.arrowWidth
    var arrowHeight: CGFloat = DockStackLayout.arrowHeight
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in bounds: CGRect) -> Path {
        let rect = bounds.insetBy(dx: insetAmount, dy: insetAmount)
        guard rect.width > 0, rect.height > 0 else { return Path() }
        guard let rawArrowX = arrowX, arrowHeight > 0 else {
            let r = min(cornerRadius, rect.width / 2, rect.height / 2)
            return Path(roundedRect: rect, cornerSize: CGSize(width: r, height: r), style: .continuous)
        }
        let bodyHeight = max(0, rect.height - arrowHeight)
        let r = min(cornerRadius, rect.width / 2, bodyHeight / 2)
        let bodyBottom = rect.minY + bodyHeight
        let halfArrow = min(arrowWidth / 2, max(0, rect.width / 2 - r))
        let ax = min(max(rawArrowX, rect.minX + r + halfArrow + 4), rect.maxX - r - halfArrow - 4)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r,
                    startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: bodyBottom - r))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: bodyBottom - r), radius: r,
                    startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: ax + halfArrow, y: bodyBottom))
        path.addQuadCurve(to: CGPoint(x: ax + 2, y: rect.maxY - 1.2),
                          control: CGPoint(x: ax + halfArrow * 0.5, y: bodyBottom))
        path.addQuadCurve(to: CGPoint(x: ax - 2, y: rect.maxY - 1.2),
                          control: CGPoint(x: ax, y: rect.maxY + 0.6))
        path.addQuadCurve(to: CGPoint(x: ax - halfArrow, y: bodyBottom),
                          control: CGPoint(x: ax - halfArrow * 0.5, y: bodyBottom))
        path.addLine(to: CGPoint(x: rect.minX + r, y: bodyBottom))
        path.addArc(center: CGPoint(x: rect.minX + r, y: bodyBottom - r), radius: r,
                    startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r,
                    startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

private struct DockAppGrid: View {
    @ObservedObject var core: CoreSession
    @ObservedObject var anchorState: DockStackAnchorState
    @State var selectedHostID: String?
    @State private var hoveredAppID: RemoteApp.LibraryID?
    let columns: Int
    let openLauncher: () -> Void
    let dismiss: () -> Void
    let selectionChanged: (String?) -> Void
    let layoutChanged: (DockStackLayout) -> Void

    var body: some View {
        let catalog = core.dockCatalog(selection: selectedHostID)
        let bubble = DockStackBubbleShape(cornerRadius: DockStackLayout.cornerRadius, arrowX: anchorState.arrowX)
        return VStack(spacing: DockStackLayout.headerSpacing) {
            ZStack {
                headerTitle(catalog: catalog)
                    .padding(.horizontal, 36)
                HStack {
                    Spacer()
                    Button(action: openLauncher) {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text("Open SRA"))
                    .accessibilityLabel(Text("Open SRA"))
                }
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
                .font(.system(size: 12.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !catalog.canUseApps {
                    Text("Browse only. Connect in SRA to use these apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .frame(height: DockStackLayout.browseNoticeHeight)
                }
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DockStackLayout.columnSpacing), count: columns),
                              spacing: DockStackLayout.rowSpacing) {
                        ForEach(catalog.apps, id: \.libraryID) { app in
                            if catalog.canUseApps {
                                appTile(app)
                            } else {
                                tileLabel(app, interactive: false)
                            }
                        }
                    }
                    .padding(DockStackLayout.gridInset)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(catalog.host?.id)
            }
        }
        .padding(.top, DockStackLayout.padding)
        .padding(.horizontal, DockStackLayout.padding)
        .padding(.bottom, DockStackLayout.padding + (anchorState.arrowX == nil ? 0 : DockStackLayout.arrowHeight))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: bubble)
        .overlay(bubble.strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75))
        .onChange(of: selectedHostID) { _, selection in selectionChanged(selection) }
        .onChange(of: catalog.layout) { _, layout in layoutChanged(layout) }
    }

    @ViewBuilder
    private func headerTitle(catalog: DockHostCatalog) -> some View {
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
                    Text(host.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel(Text("Choose a Mac"))
                .accessibilityValue(Text(host.name))
            } else {
                Text(host.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
        } else {
            Text("Shared Applications")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func appTile(_ app: RemoteApp) -> some View {
        Button {
            core.launch(app)
            dismiss()
        } label: {
            tileLabel(app, interactive: true)
        }
        .buttonStyle(.plain)
        .help(app.name)
        .onHover { isHovered in
            if isHovered {
                hoveredAppID = app.libraryID
            } else if hoveredAppID == app.libraryID {
                hoveredAppID = nil
            }
        }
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

    private func tileLabel(_ app: RemoteApp, interactive: Bool) -> some View {
        let isHovered = interactive && hoveredAppID == app.libraryID
        return VStack(spacing: 5) {
            Group {
                if let data = app.icon, let icon = NSImage(data: data) {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Text(DockAppPlaceholder.monogram(name: app.name))
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DockAppPlaceholder.tint(id: app.id).opacity(0.22),
                                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
            }
            .frame(width: 56, height: 56)
            .grayscale(interactive ? 0 : 1)
            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
            .accessibilityHidden(true)
            Text(app.name)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(height: 15)
        }
        .frame(maxWidth: .infinity)
        .padding(4)
        .frame(height: DockStackLayout.tileHeight)
        .opacity(interactive ? 1 : 0.48)
        .background(Color.primary.opacity(isHovered ? 0.09 : 0),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
    }
}
