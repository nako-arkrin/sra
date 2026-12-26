import AppKit
import SwiftUI

@main
enum SRAEntry {
    @MainActor static func main() {
        #if DEBUG || SRA_EXPERIMENTAL_TRIAL
        if CommandLine.arguments.dropFirst().first == "--sra-proxy-helper" { RemoteProxyHelper.run(); return }
        #endif
        #if DEBUG
        if CommandLine.arguments.dropFirst().first == "--sra-simulated-proxy" { SimulatedProxy.run(); return }
        #endif
        SRAApp.main()
    }
}

struct SRAApp: App {
    @NSApplicationDelegateAdaptor(SRAApplicationDelegate.self) private var appDelegate
    @AppStorage("setupComplete") private var setupComplete = false
    @AppStorage("role") private var role: DeviceRole = .both
    @AppStorage("onboardingStep") private var onboardingStep: OnboardingStep = .welcome
    @AppStorage("sharingPaused") private var sharingPaused = false
    @AppStorage("backgroundSharingNoticeSeen") private var backgroundSharingNoticeSeen = false
    @StateObject private var model: AppModel
    @StateObject private var permissions = Permissions()
    @State private var showReadiness = false
    @FocusedValue(\.findApplications) private var findApplications

    init() {
        _ = StageDiagnostics.buffer
        let args = CommandLine.arguments
        let profile = args.firstIndex(of: "--sra-profile").flatMap { index in
            args.indices.contains(index + 1) ? args[index + 1] : nil
        }.flatMap { name in
            name.range(of: "^[A-Za-z0-9-]{1,40}$", options: .regularExpression) != nil ? name : nil
        }
        #if SRA_INTEGRATED_PREVIEW
        let storageProfile = "preview-integrated.\(profile ?? "default")"
        #elseif SRA_EXPERIMENTAL_TRIAL
        let storageProfile = "remote-window-trial.\(profile ?? "default")"
        #else
        let storageProfile = profile ?? "default"
        #endif
        let defaults = (profile == nil ? nil : UserDefaults(suiteName: "io.github.nako-arkrin.sra.profile.\(storageProfile)")) ?? .standard
        _setupComplete = AppStorage(wrappedValue: false, "setupComplete", store: defaults)
        _role = AppStorage(wrappedValue: .both, "role", store: defaults)
        _onboardingStep = AppStorage(wrappedValue: .welcome, "onboardingStep", store: defaults)
        _sharingPaused = AppStorage(wrappedValue: false, "sharingPaused", store: defaults)
        _backgroundSharingNoticeSeen = AppStorage(wrappedValue: false, "backgroundSharingNoticeSeen", store: defaults)
        _model = StateObject(wrappedValue: AppModel(defaults: defaults, profile: storageProfile, name: profile))
    }

    var body: some Scene {
        Window("Seamless Remote Applications", id: "launcher") {
            Group {
                if setupComplete {
                    Launcher(model: model, core: model.core, permissions: permissions, role: role,
                             sharingPaused: sharingPaused, showReadiness: $showReadiness)
                } else {
                    Onboarding(model: model, permissions: permissions, role: $role, sharing: $model.sharing, savedStep: $onboardingStep) {
                        setupComplete = true
                        showReadiness = role.connects
                    }
                }
            }
            .frame(minWidth: 700, minHeight: 560)
            .onAppear { model.reloadApps() }
            .onChange(of: serviceConfiguration, initial: true) { _, _ in syncServices() }
            .background(WindowCloseObserver(
                shouldShowNotice: setupComplete && role.hosts && !sharingPaused && !backgroundSharingNoticeSeen,
                didFindWindow: { appDelegate.launcherWindow = $0 }
            ) {
                backgroundSharingNoticeSeen = true
            })
            .onChange(of: keepRunning, initial: true) { _, value in
                appDelegate.keepRunningAfterLastWindow = value
            }
            .modifier(DockStackConnection(delegate: appDelegate, core: model.core, enabled: dockStackEnabled))
            .onOpenURL { url in
                if CoreSession.experimentalRemoteWindows && url.isFileURL {
                    model.core.pendingOpenFileURL = url
                }
            }
        }
        .defaultSize(width: 860, height: 610)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About \(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "SRA")") {
                    var options: [NSApplication.AboutPanelOptionKey: Any] = [.credits: Self.aboutCredits()]
                    if let version = SRAVersion.displayVersion() {
                        options[.applicationVersion] = version
                        options[.version] = ""
                    }
                    NSApp.orderFrontStandardAboutPanel(options: options)
                }
            }
            CommandGroup(after: .textEditing) {
                Button("Find Applications") { findApplications?() }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(findApplications == nil)
            }
        }

        Settings {
            SettingsView(model: model, core: model.core, permissions: permissions, role: $role, sharing: $model.sharing)
                .background(SettingsWindowStyle())
                .onChange(of: serviceConfiguration, initial: true) { _, _ in syncServices() }
                .onChange(of: keepRunning, initial: true) { _, value in
                    appDelegate.keepRunningAfterLastWindow = value
                }
                .modifier(DockStackConnection(delegate: appDelegate, core: model.core, enabled: dockStackEnabled))
        }

        MenuBarExtra(isInserted: .constant(hostRunsInBackground)) {
            HostMenu(core: model.core, role: role, paused: sharingPaused) {
                sharingPaused.toggle()
                syncServices()
            }
        } label: {
            HostMenuLabel(core: model.core)
        }
    }

    private static func aboutCredits() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        let heading: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let text = NSMutableAttributedString(string: String(localized: "Acknowledgements") + "\n", attributes: heading)
        let entries: [(String, String)] = [
            ("OpenUU", "https://github.com/onekb/OpenUU"),
            ("Sunshine", "https://github.com/LizardByte/Sunshine"),
            ("DeskPad", "https://github.com/Stengo/DeskPad"),
            ("Quinn", "https://github.com/quinn-rs/quinn"),
            ("rustls", "https://github.com/rustls/rustls"),
        ]
        for (index, entry) in entries.enumerated() {
            if index > 0 { text.append(NSAttributedString(string: " · ", attributes: base)) }
            var attrs = base
            if let url = URL(string: entry.1) { attrs[.link] = url }
            text.append(NSAttributedString(string: entry.0, attributes: attrs))
        }
        return text
    }

    private var hostRunsInBackground: Bool { setupComplete && role.hosts }
    private var dockStackEnabled: Bool { setupComplete && role.connects && CoreSession.experimentalRemoteWindows }
    private var keepRunning: Bool { hostRunsInBackground || dockStackEnabled }

    private var serviceConfiguration: ServiceConfiguration {
        ServiceConfiguration(activeRole: role.serviceRole(setupComplete: setupComplete, sharingPaused: sharingPaused),
                             keepTrustWhenInactive: hostRunsInBackground)
    }

    private func syncServices() {
        appDelegate.core = model.core
        let configuration = serviceConfiguration
        model.core.start(role: configuration.activeRole, keepTrustWhenInactive: configuration.keepTrustWhenInactive)
    }
}

private struct ServiceConfiguration: Equatable {
    let activeRole: DeviceRole?
    let keepTrustWhenInactive: Bool
}

@MainActor
final class SRAApplicationDelegate: NSObject, NSApplicationDelegate {
    var keepRunningAfterLastWindow = false
    var dockStack: DockAppStack?
    weak var launcherWindow: NSWindow?
    weak var core: CoreSession?
    private var awaitingDisconnect = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if awaitingDisconnect { return .terminateLater }
        core?.sharedDrive.stop()
        guard let core, core.connected != nil || core.sharedDrive.busy else { return .terminateNow }
        core.disconnectForTermination()
        guard core.disconnecting || core.sharedDrive.busy else { return .terminateNow }
        awaitingDisconnect = true
        // Keep the signaling bridge alive long enough for the control FIN.
        Task { @MainActor in
            for step in 0..<100 {
                if !core.sharedDrive.busy && (!core.disconnecting || step >= 30) { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            self.awaitingDisconnect = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !keepRunningAfterLastWindow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let dockStack else { return true }
        dockStack.toggle()
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard dockStack != nil else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Open SRA"), action: #selector(openLauncher), keyEquivalent: "")
            .target = self
        return menu
    }

    @objc private func openLauncher() { dockStack?.openLauncher() }
}

private struct DockStackConnection: ViewModifier {
    let delegate: SRAApplicationDelegate
    let core: CoreSession
    let enabled: Bool
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onChange(of: enabled, initial: true) { _, enabled in
            if enabled {
                if delegate.dockStack == nil {
                    delegate.dockStack = DockAppStack(core: core, isLauncherVisible: { [weak delegate] in
                        guard let window = delegate?.launcherWindow else { return false }
                        return window.isVisible && !window.isMiniaturized
                    }, openLauncher: { [openWindow] in
                        openWindow(id: "launcher")
                        NSApp.activate()
                    })
                }
            } else {
                delegate.dockStack?.dismiss()
                delegate.dockStack = nil
            }
        }
    }
}

private struct HostMenuLabel: View {
    @ObservedObject var core: CoreSession

    var body: some View {
        let pending = core.hasHostPairingRequest
        Image(systemName: pending ? "person.badge.plus" : "macwindow.on.rectangle")
            .accessibilityLabel(pending ? Text("Pairing Request Pending") : Text("SRA Sharing"))
    }
}

private struct HostMenu: View {
    @ObservedObject var core: CoreSession
    let role: DeviceRole
    let paused: Bool
    let toggleSharing: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(paused ? "Sharing Stopped" : core.hosting ? "Sharing in Background" : "Sharing Offline")
        if core.hostPeers.isEmpty {
            Text("No connected devices")
        } else {
            ForEach(core.hostPeers) { peer in
                Text("Connected: \(peer.name)")
            }
        }
        Divider()
        if core.hasHostPairingRequest {
            Button("Review Pairing Request", action: openLauncher)
        }
        Button("Open SRA", action: openLauncher)
        Button(paused ? "Start Sharing" : "Stop Sharing", action: toggleSharing)
        CopyDiagnosticsButton(role: role)
        Divider()
        Button("Quit SRA") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func openLauncher() {
        openWindow(id: "launcher")
        NSApp.activate()
    }
}

private struct WindowCloseObserver: NSViewRepresentable {
    let shouldShowNotice: Bool
    let didFindWindow: (NSWindow) -> Void
    let didShowNotice: () -> Void

    final class TrackingView: NSView {
        var didFindWindow: ((NSWindow) -> Void)?
        var onClose: (() -> Void)?
        private var titleBarMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            stopTitleBarMonitor()
            if let window {
                didFindWindow?(window)
                NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose),
                                                       name: NSWindow.willCloseNotification, object: window)
                titleBarMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                    guard let window = self?.window,
                          event.window === window, event.clickCount == 2, !window.styleMask.contains(.fullScreen),
                          TitleBarDoubleClick.isInTitleBar(event.locationInWindow, of: window) else { return event }
                    TitleBarDoubleClick.preferredAction.perform(on: window)
                    return nil
                }
            }
        }

        func stopTitleBarMonitor() {
            if let titleBarMonitor {
                NSEvent.removeMonitor(titleBarMonitor)
                self.titleBarMonitor = nil
            }
        }

        @objc private func windowWillClose() { onClose?() }
    }

    func makeNSView(context: Context) -> TrackingView { TrackingView() }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.didFindWindow = didFindWindow
        if let window = view.window { didFindWindow(window) }
        view.onClose = shouldShowNotice ? {
            didShowNotice()
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = String(localized: "SRA keeps sharing after you close this window")
                alert.informativeText = String(localized: "Use the SRA icon in the menu bar to reopen SRA, stop sharing, or quit.")
                alert.runModal()
            }
        } : nil
    }

    static func dismantleNSView(_ view: TrackingView, coordinator: ()) {
        view.stopTitleBarMonitor()
    }
}

private struct SettingsWindowStyle: NSViewRepresentable {
    final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titleVisibility = .hidden
        }
    }

    func makeNSView(context: Context) -> NSView { WindowView() }
    func updateNSView(_ view: NSView, context: Context) {}
}

enum OnboardingStep: Int, CaseIterable {
    case welcome, role, sharing, permissions

    static func steps(for role: DeviceRole) -> [Self] {
        role.hosts ? allCases : [.welcome, .role, .permissions]
    }

    func resumed(for role: DeviceRole) -> Self {
        Self.steps(for: role).contains(self) ? self : .permissions
    }
}

struct Onboarding: View {
    @ObservedObject var model: AppModel
    @ObservedObject var permissions: Permissions
    @Binding var role: DeviceRole
    @Binding var sharing: SharingMode
    @Binding var savedStep: OnboardingStep
    let finish: () -> Void

    @FocusState private var roleFocused: Bool

    private var step: OnboardingStep {
        get { savedStep.resumed(for: role) }
        nonmutating set { savedStep = newValue }
    }

    private var steps: [OnboardingStep] {
        OnboardingStep.steps(for: role)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 16) {
                switch step {
                case .welcome: welcome
                case .role: roleStep
                case .sharing: sharingStep
                case .permissions: permissionsStep
                }
            }
            .frame(maxWidth: 570, maxHeight: .infinity)
            .padding(.horizontal, 32)
            .padding(.vertical, 20)

            Divider()
            HStack {
                Button("Back") {
                    if let index = steps.firstIndex(of: step), index > 0 { step = steps[index - 1] }
                }
                .disabled(step == .welcome)
                Spacer()
                Text("Step \((steps.firstIndex(of: step) ?? 0) + 1) of \(steps.count)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer()
                Button(step == .permissions ? "Open Launcher" : "Continue") {
                    if let index = steps.firstIndex(of: step), index + 1 < steps.count {
                        step = steps[index + 1]
                    } else {
                        finish()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(18)
        }
    }

    private var welcome: some View {
        VStack(spacing: 24) {
            header("Seamless Remote Applications", subtitle: "Find apps shared by another Mac.",
                   icon: "macwindow.on.rectangle")
            VStack(alignment: .leading, spacing: 17) {
                feature("Browse apps from another Mac", "Find shared apps on nearby Macs in one launcher.",
                        icon: "macbook.and.iphone")
                feature("Connect across networks", "Connect directly when possible. You can add your own fallback relay in Network settings.",
                        icon: "network")
                #if SRA_EXPERIMENTAL_TRIAL
                feature("Experimental remote windows", "Try opening a shared app after pairing. Remote windows are not yet verified end to end.",
                        icon: "macwindow")
                #else
                feature("Remote windows are not yet available", "This preview supports pairing and browsing shared apps.",
                        icon: "macwindow")
                #endif
                feature("You decide what to share", "Choose who can connect and which apps they can access.",
                        icon: "lock.shield")
            }
        }
    }

    private var roleStep: some View {
        VStack(spacing: 16) {
            header("Set Up This Mac", subtitle: "You can change how you use this Mac in Settings.",
                   icon: "desktopcomputer")
            Picker("Use this Mac as", selection: $role) {
                ForEach(DeviceRole.allCases) { choice in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(choice.title).fontWeight(.semibold)
                        Text(choice.detail).foregroundStyle(.secondary)
                    }
                    .tag(choice)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityLabel("Use this Mac as")
            .focusable(interactions: .edit)
            .focused($roleFocused)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                let roles = DeviceRole.allCases
                guard let index = roles.firstIndex(of: role) else { return .ignored }
                role = roles[max(0, min(roles.count - 1, index + (press.key == .upArrow ? -1 : 1)))]
                return .handled
            }
            .padding(12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        }
        .defaultFocus($roleFocused, true, priority: .userInitiated)
        .onAppear { roleFocused = true }
    }

    private var sharingStep: some View {
        VStack(spacing: 12) {
            header("Choose What to Share", subtitle: "Only Macs you pair with can see the apps you share.",
                   icon: "square.grid.2x2")
            SharingPicker(model: model, sharing: $sharing)
            Text("Allow access to open windows is off by default. After pairing, enable it for individual devices in Sharing settings. It applies only to shared apps.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var permissionsStep: some View {
        ScrollView {
            VStack(spacing: 14) {
                header("Review Permissions", subtitle: "Change these permissions any time in System Settings.",
                       icon: "checkmark.shield")
                PermissionSteps(permissions: permissions, host: role.hosts)
            }
        }
    }

    private func header(_ title: LocalizedStringKey, subtitle: LocalizedStringKey, icon: String) -> some View {
        VStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 53, weight: .light))
                .foregroundStyle(Color.accentColor.gradient)
                .padding(.bottom, 5)
                .accessibilityHidden(true)
            Text(title).font(.largeTitle.weight(.semibold)).multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle).font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    private func feature(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, icon: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title2).foregroundStyle(Color.accentColor)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary)
            }
        }
    }
}

struct SharingPicker: View {
    @ObservedObject var model: AppModel
    @Binding var sharing: SharingMode
    @State private var query = ""
    @State private var keyboardRow: String?
    @State private var showUnavailable = false
    @FocusState private var checklistFocused: Bool

    private var filtered: [InstalledApp] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.installed.filter { term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) }
    }

    private var duplicateBundles: Set<String> {
        Set(Dictionary(grouping: model.installed, by: \.bundleID).filter { $0.value.count > 1 }.keys)
    }

    private var selectedCount: Int {
        InstalledApp.availableSelection(model.selected, in: model.installed).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Share", selection: $sharing) {
                ForEach(SharingMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 9) {
                if sharing == .selected {
                    AppSearchField(query: $query, prompt: "Find installed apps") {
                        guard let first = filtered.first else { return false }
                        keyboardRow = first.id
                        checklistFocused = true
                        return true
                    }
                    .frame(height: 25)
                    Group {
                        if filtered.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: query.isEmpty ? "square.grid.2x2" : "magnifyingglass")
                                    .font(.title2)
                                Text(query.isEmpty ? "No installed apps found" : "No matching applications")
                                    .font(.headline)
                                if !query.isEmpty {
                                    Button("Clear Search") { query = "" }
                                        .buttonStyle(.link)
                                }
                            }
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            appList
                        }
                    }
                    .frame(height: 181)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                    if !model.unavailableSelections.isEmpty {
                        HStack {
                            Text("\(selectedCount) selected · \(model.unavailableSelections.count) unavailable")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Manage Unavailable Apps") { showUnavailable = true }
                                .buttonStyle(.link)
                                .popover(isPresented: $showUnavailable) { unavailableList }
                        }
                    } else if selectedCount == 0 {
                        Text("No apps selected. Paired Macs won’t see any apps.").font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(selectedCount) selected").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Paired Macs can see all eligible apps in Applications, your Applications folder, and System Applications.")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 250, maxHeight: 250, alignment: .topLeading)
        }
        .onAppear { model.reloadApps() }
    }

    private var unavailableList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Unavailable Apps").font(.headline)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(model.unavailableSelections, id: \.id) { app in
                        Toggle(isOn: Binding(get: { model.selected.contains(app.id) }, set: { enabled in
                            if !enabled {
                                model.selected.remove(app.id)
                                if model.unavailableSelections.isEmpty { showUnavailable = false }
                            }
                        })) {
                            Text(app.name)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .frame(width: 350, height: 190)
    }

    private var appList: some View {
        let duplicates = duplicateBundles
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filtered) { app in
                        Toggle(isOn: Binding(get: { model.selected.contains(app.id) }, set: { selected in
                            if selected { model.selected.insert(app.id) } else { model.selected.remove(app.id) }
                        })) {
                            HStack(spacing: 8) {
                                Image(nsImage: app.icon).resizable().frame(width: 24, height: 24)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.name)
                                    if duplicates.contains(app.bundleID) {
                                        Text([app.version, app.url.path].compactMap { $0 }.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .toggleStyle(.checkbox)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(checklistFocused && keyboardRow == app.id ? Color.accentColor.opacity(0.2) : .clear)
                        .id(app.id)
                        Divider().padding(.leading, 33)
                    }
                }
            }
            .focusable(interactions: .edit)
            .focused($checklistFocused)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                let apps = filtered
                guard !apps.isEmpty else { return .ignored }
                let offset = press.key == .upArrow ? -1 : 1
                let index = apps.firstIndex { $0.id == keyboardRow } ?? (offset < 0 ? apps.count : -1)
                keyboardRow = apps[max(0, min(apps.count - 1, index + offset))].id
                return .handled
            }
            .onKeyPress(.space) {
                guard let id = keyboardRow, filtered.contains(where: { $0.id == id }) else { return .ignored }
                if model.selected.remove(id) == nil { model.selected.insert(id) }
                return .handled
            }
            .accessibilityLabel("Installed applications")
            .onChange(of: checklistFocused) { _, focused in
                if focused && !filtered.contains(where: { $0.id == keyboardRow }) { keyboardRow = filtered.first?.id }
            }
            .onChange(of: keyboardRow) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct AppSearchField: NSViewRepresentable {
    @Binding var query: String
    let prompt: String.LocalizationValue
    var moveDown: () -> Bool = { false }
    var focusRequest = 0

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = String(localized: prompt)
        field.setAccessibilityLabel(field.placeholderString)
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.moveDown = moveDown
        if field.stringValue != query { field.stringValue = query }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { [weak field] in
                guard let field else { return }
                field.window?.makeFirstResponder(field)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(query: $query) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        @Binding var query: String
        var moveDown: () -> Bool = { false }
        var focusRequest = 0

        init(query: Binding<String>) { _query = query }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { query = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.moveDown(_:)) { return moveDown() }
            guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            textView.string = ""
            control.stringValue = ""
            query = ""
            return true
        }
    }
}

struct CopyDiagnosticsButton: View {
    let role: DeviceRole

    var body: some View {
        Button("Copy Diagnostics") { copy(to: .general) }
    }

    func copy(to pasteboard: NSPasteboard, buffer: DiagnosticBuffer = StageDiagnostics.buffer) {
        let report = buffer.report(role: role)
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var core: CoreSession
    @ObservedObject var permissions: Permissions
    @Binding var role: DeviceRole
    @Binding var sharing: SharingMode
    @AppStorage("SRAEnablePersistentContentCapture") private var persistentCapture = false

    var body: some View {
        TabView {
            Form {
                Picker("Use this Mac as", selection: $role) {
                    ForEach(DeviceRole.allCases) { role in
                        Text(role.title).tag(role)
                    }
                }
                if CoreSession.experimentalRemoteWindows, role.connects {
                    Toggle("Play remote app audio", isOn: $core.playAppAudio)
                }
                if let version = SRAVersion.displayVersion() {
                    LabeledContent("Version") {
                        Text(verbatim: version)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                CopyDiagnosticsButton(role: role)
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gear") }

            Form {
                if role.hosts {
                    Section("Shared Apps") { SharingPicker(model: model, sharing: $sharing) }
                    if CoreSession.experimentalRemoteWindows {
                        Toggle("Share app audio", isOn: $core.shareAppAudio)
                        Section {
                            Toggle("Use a virtual display", isOn: $core.useVirtualDisplay)
                        } footer: {
                            Text("Move shared windows to the virtual display during a remote session. Existing windows require “Allow access to open windows”. Requires Accessibility and Screen Recording.")
                        }
                    }
                }
                Section {
                    if core.pairedDevices.isEmpty {
                        Text("No paired devices").foregroundStyle(.secondary)
                    }
                    ForEach(core.pairedDevices) { device in
                        VStack(alignment: .leading, spacing: 8) {
                            Label(device.name, systemImage: "desktopcomputer")
                            if role.hosts && core.pairedClients.contains(where: { $0.id == device.id }) {
                                if CoreSession.experimentalRemoteWindows {
                                    Toggle("Allow full Screen Sharing", isOn: Binding(get: {
                                        model.remoteDesktopPeers.contains(device.id)
                                    }, set: { enabled in
                                        if enabled {
                                            model.remoteDesktopPeers.insert(device.id)
                                        } else {
                                            model.remoteDesktopPeers.remove(device.id)
                                        }
                                    }))
                                    Text("Off by default. Lets this device open a full Screen Sharing desktop window (independent virtual display or physical screen) alongside individual apps.")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                                Toggle("Allow access to open windows", isOn: Binding(get: {
                                    model.openWindowPeers.contains(device.id)
                                }, set: { enabled in
                                    if enabled {
                                        model.openWindowPeers.insert(device.id)
                                    } else {
                                        model.openWindowPeers.remove(device.id)
                                    }
                                }))
                                Text("Off by default. This lets this device access windows that are already open, and only in shared apps. It does not change pairing or reconnection.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                Toggle("Allow file drops and opening files", isOn: Binding(get: {
                                    model.fileSharingPeers.contains(device.id)
                                }, set: { enabled in
                                    if enabled {
                                        model.fileSharingPeers.insert(device.id)
                                    } else {
                                        model.fileSharingPeers.remove(device.id)
                                    }
                                }))
                                Text("Off by default. Lets this device drop local files onto shared windows or open them with shared apps.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                SharedFolderSettings(core: core, peer: device.id)
                            } else if role.hosts {
                                Text("Incoming access requires local pairing approval.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Button("Forget Device", role: .destructive) {
                                core.forget(device)
                                if !core.pairedDevices.contains(where: { $0.id == device.id }) {
                                    model.openWindowPeers.remove(device.id)
                                    model.fileSharingPeers.remove(device.id)
                                    model.remoteDesktopPeers.remove(device.id)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Paired Devices")
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Sharing", systemImage: "square.and.arrow.up") }

            NetworkSettings(core: core, role: role)
                .tabItem { Label("Network", systemImage: "network") }

            ScrollView {
                PermissionSteps(permissions: permissions, host: role.hosts).padding()
            }
            .tabItem { Label("Permissions", systemImage: "checkmark.shield") }

            if role.hosts && PersistentCaptureAvailability.showsEntry(enabled: persistentCapture) {
                Form {
                    Section("Persistent Content Capture") {
                        Text("This build has Apple’s Persistent Content Capture entitlement. Screen Recording permission and other macOS requirements still apply.")
                    }
                }
                .formStyle(.grouped)
                .tabItem { Label("Advanced", systemImage: "gearshape.2") }
            }
        }
        .frame(width: 610, height: 480)
    }
}

extension DeviceRole {
    var title: LocalizedStringKey { LocalizedStringKey(rawValue) }
}

extension SharingMode {
    var title: LocalizedStringKey { LocalizedStringKey(rawValue) }
}
