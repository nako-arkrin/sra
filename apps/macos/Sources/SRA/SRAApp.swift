import SwiftUI

@main
struct SRAApp: App {
    @AppStorage("setupComplete") private var setupComplete = false
    @AppStorage("role") private var role: DeviceRole = .both
    @AppStorage("sharingMode") private var sharing: SharingMode = .selected
    @StateObject private var model: AppModel
    @StateObject private var permissions = Permissions()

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
        _sharing = AppStorage(wrappedValue: .selected, "sharingMode", store: defaults)
        _model = StateObject(wrappedValue: AppModel(defaults: defaults, profile: profile ?? "default", name: profile))
    }

    var body: some Scene {
        Window("Seamless Remote Applications", id: "launcher") {
            Group {
                if setupComplete {
                    Launcher(model: model, core: model.core, role: role)
                } else {
                    Onboarding(model: model, permissions: permissions, role: $role, sharing: $sharing) {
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

        Settings {
            SettingsView(model: model, core: model.core, permissions: permissions, role: $role, sharing: $sharing)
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
                .keyboardShortcut(.cancelAction)
                .disabled(step == .welcome)
                Spacer()
                HStack(spacing: 7) {
                    ForEach(steps, id: \.self) { item in
                        Circle()
                            .fill(item == step ? Color.accentColor : Color.secondary.opacity(0.3))
                            .frame(width: 6, height: 6)
                    }
                }
                .accessibilityLabel("Setup progress")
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
            VStack(spacing: 4) {
                ForEach(DeviceRole.allCases) { choice in
                    Button {
                        role = choice
                    } label: {
                        HStack(spacing: 15) {
                            Image(systemName: choice.icon).font(.title2)
                                .foregroundStyle(Color.accentColor).frame(width: 30)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(choice.title).fontWeight(.semibold)
                                Text(choice.detail).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if choice == role {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(12)
                        .background(choice == role ? Color.accentColor.opacity(0.09) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(choice == role ? .isSelected : [])
                }
            }
            .padding(5)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var sharingStep: some View {
        VStack(spacing: 12) {
            header("Choose What to Share", subtitle: "Only Macs you pair with can see the apps you share.",
                   icon: "square.grid.2x2")
            SharingPicker(model: model, sharing: $sharing)
        }
    }

    private var permissionsStep: some View {
        VStack(spacing: 14) {
            header("Review Permissions", subtitle: "Change these permissions any time in System Settings.",
                   icon: "checkmark.shield")
            PermissionSteps(permissions: permissions, host: role.hosts)
        }
    }

    private func header(_ title: LocalizedStringKey, subtitle: LocalizedStringKey, icon: String) -> some View {
        VStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 53, weight: .light))
                .foregroundStyle(Color.accentColor.gradient)
                .padding(.bottom, 5)
            Text(title).font(.largeTitle.weight(.semibold)).multilineTextAlignment(.center)
            Text(subtitle).font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    private func feature(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, icon: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title2).foregroundStyle(Color.accentColor)
                .frame(width: 32)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Share", selection: $sharing) {
                ForEach(SharingMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            if sharing == .selected {
                TextField("Find installed apps", text: $query)
                List {
                    ForEach(model.installed.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { app in
                        Toggle(isOn: Binding(get: { model.selected.contains(app.id) }, set: { selected in
                            if selected { model.selected.insert(app.id) } else { model.selected.remove(app.id) }
                        })) {
                            Label {
                                Text(app.name)
                            } icon: {
                                Image(nsImage: app.icon).resizable().frame(width: 24, height: 24)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                Text("\(model.selected.count) selected")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("All installed apps in Applications and System Applications are visible to paired Macs.")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
        }
        .onAppear { model.reloadApps() }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var core: CoreSession
    @ObservedObject var permissions: Permissions
    @Binding var role: DeviceRole
    @Binding var sharing: SharingMode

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
