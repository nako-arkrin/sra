import AppKit
import SwiftUI

@main
struct SRAApp: App {
    @AppStorage("setupComplete") private var setupComplete = false
    @AppStorage("role") private var role: DeviceRole = .both
    @StateObject private var model: AppModel
    @StateObject private var permissions = Permissions()
    @FocusedValue(\.findApplications) private var findApplications

    init() {
        let args = CommandLine.arguments
        let profile = args.firstIndex(of: "--sra-profile").flatMap { index in
            args.indices.contains(index + 1) ? args[index + 1] : nil
        }.flatMap { name in
            name.range(of: "^[A-Za-z0-9-]{1,40}$", options: .regularExpression) != nil ? name : nil
        }
        let defaults = profile.flatMap { UserDefaults(suiteName: "io.github.nako-arkrin.sra.profile.\($0)") } ?? .standard
        _setupComplete = AppStorage(wrappedValue: false, "setupComplete", store: defaults)
        _role = AppStorage(wrappedValue: .both, "role", store: defaults)
        _model = StateObject(wrappedValue: AppModel(defaults: defaults, profile: profile ?? "default", name: profile))
    }

    var body: some Scene {
        Window("Seamless Remote Applications", id: "launcher") {
            Group {
                if setupComplete {
                    Launcher(model: model, core: model.core, role: role)
                } else {
                    Onboarding(model: model, permissions: permissions, role: $role, sharing: $model.sharing) {
                        setupComplete = true
                    }
                }
            }
            .frame(minWidth: 700, minHeight: 560)
            .onAppear { model.reloadApps() }
            .onChange(of: role, initial: true) { _, role in
                if setupComplete { model.core.start(role: role) }
            }
            .onChange(of: setupComplete) { _, complete in
                if complete { model.core.start(role: role) }
            }
        }
        .defaultSize(width: 860, height: 610)
        .commands {
            CommandGroup(after: .textEditing) {
                Button("Find Applications") { findApplications?() }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(findApplications == nil)
            }
        }

        Settings {
            SettingsView(model: model, core: model.core, permissions: permissions, role: $role, sharing: $model.sharing)
        }
    }
}

struct Onboarding: View {
    @ObservedObject var model: AppModel
    @ObservedObject var permissions: Permissions
    @Binding var role: DeviceRole
    @Binding var sharing: SharingMode
    let finish: () -> Void

    @State private var step = Step.welcome
    @FocusState private var roleFocused: Bool

    private enum Step: Int, CaseIterable {
        case welcome, role, sharing, permissions
    }

    private var steps: [Step] {
        role.hosts ? Step.allCases : [.welcome, .role, .permissions]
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
                HStack(spacing: 7) {
                    ForEach(steps, id: \.self) { item in
                        Circle()
                            .fill(item == step ? Color.accentColor : Color.secondary.opacity(0.3))
                            .frame(width: 6, height: 6)
                    }
                }
                .accessibilityRepresentation {
                    Text("Step \((steps.firstIndex(of: step) ?? 0) + 1) of \(steps.count)")
                        .accessibilityAddTraits(.updatesFrequently)
                }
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
            header("Seamless Remote Applications", subtitle: "Your apps, on whichever Mac you’re using.",
                   icon: "macwindow.on.rectangle")
            VStack(alignment: .leading, spacing: 17) {
                feature("Open apps from another Mac", "Find shared apps on nearby Macs in one launcher.",
                        icon: "macbook.and.iphone")
                feature("Work in native windows", "Open remote apps in their own windows, alongside local apps.",
                        icon: "macwindow")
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
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gear") }

            Form {
                if role.hosts {
                    Section("Shared Apps") { SharingPicker(model: model, sharing: $sharing) }
                }
                Section {
                    if core.paired.isEmpty {
                        Text("No paired devices").foregroundStyle(.secondary)
                    }
                    ForEach(core.paired) { device in
                        VStack(alignment: .leading, spacing: 8) {
                            Label(device.name, systemImage: "desktopcomputer")
                            if role.hosts {
                                Toggle("Allow access to open windows", isOn: Binding(get: {
                                    model.openWindowPeers.contains(device.id)
                                }, set: { enabled in
                                    if enabled {
                                        model.openWindowPeers.insert(device.id)
                                    } else {
                                        model.openWindowPeers.remove(device.id)
                                    }
                                }))
                            }
                            Button("Forget Device", role: .destructive) {
                                core.forget(device)
                                if !core.paired.contains(device) { model.openWindowPeers.remove(device.id) }
                            }
                        }
                    }
                } header: {
                    Text("Paired Devices")
                } footer: {
                    if role.hosts {
                        Text("Off by default. A paired device can reconnect without approval, but it can access existing windows only if you allow it here. This applies only to shared apps.")
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Sharing", systemImage: "square.and.arrow.up") }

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
