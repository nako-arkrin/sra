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
        let visible = screen.visibleFrame
        let size = CGSize(width: min(390, visible.width), height: min(360, visible.height))
        let position = DockStackPlacement.origin(size: size, pointer: pointer, screen: screen.frame, visible: visible,
                                                 orientation: UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation"))
        let panel = panel ?? makePanel()
        panel.setFrame(CGRect(origin: position, size: size), display: true)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() { panel?.orderOut(nil) }

    func windowDidResignKey(_ notification: Notification) {
        dismiss()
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
        panel.contentView = NSHostingView(rootView: DockAppGrid(core: core, openLauncher: { [weak self] in
            self?.panel?.orderOut(nil)
            self?.openLauncher()
        }, dismiss: { [weak self] in self?.panel?.orderOut(nil) }))
        self.panel = panel
        return panel
    }
}

private struct DockAppGrid: View {
    @ObservedObject var core: CoreSession
    let openLauncher: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Shared Applications").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Open SRA", action: openLauncher)
                    .buttonStyle(.borderless)
            }
            if core.dockApps.isEmpty {
                Group {
                    if core.connecting != nil {
                        ProgressView("Loading Shared Applications")
                    } else {
                        Text(core.connected == nil ? "Choose a Mac" : "No Shared Applications")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 6)], spacing: 8) {
                        ForEach(core.dockApps, id: \.libraryID, content: appTile)
                    }
                    .padding(3)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func appTile(_ app: RemoteApp) -> some View {
        Button {
            core.launch(app)
            dismiss()
        } label: {
            VStack(spacing: 4) {
                Group {
                    if let data = app.icon, let icon = NSImage(data: data) {
                        Image(nsImage: icon).resizable().scaledToFit()
                    } else {
                        Image(systemName: "app").font(.system(size: 36))
                    }
                }
                .frame(width: 48, height: 48)
                .accessibilityHidden(true)
                Text(app.name).font(.caption).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(4)
            .contentShape(Rectangle())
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
}
