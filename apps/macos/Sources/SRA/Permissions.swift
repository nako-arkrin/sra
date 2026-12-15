import AppKit
import ApplicationServices
import Network
import Security
import SwiftUI

enum PersistentCaptureAvailability {
    static func showsEntry(enabled: Bool, entitlement: () -> Bool = hasEntitlement) -> Bool {
        enabled && entitlement()
    }

    private static func hasEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.persistent-content-capture" as CFString, nil),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value as? Bool == true
    }
}

@MainActor
final class Permissions: ObservableObject {
    static let serviceType = "_sra._udp"

    enum NetworkStatus {
        case unchecked, checking, unverified, blocked, unavailable

        func allowsAppCards(on activeRoute: ConnectionRoute?) -> Bool {
            self != .blocked || (activeRoute != nil && activeRoute != .lan)
        }
    }

    @Published private(set) var screen = false
    @Published private(set) var accessibility = false
    @Published private(set) var network: NetworkStatus = .unchecked
    private var browser: NWBrowser?
    private var networkCheckCompletion: ((NetworkStatus) -> Void)?

    var networkLabel: LocalizedStringKey {
        switch network {
        case .unchecked: "Not checked"
        case .checking: "Waiting for permission or a network result"
        case .unverified: "Permission not verified"
        case .blocked: "Blocked"
        case .unavailable: "Unavailable"
        }
    }

    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }

    func checkNetwork() {
        checkNetwork(onResult: nil)
    }

    func checkNetwork(onResult: ((NetworkStatus) -> Void)?) {
        if let onResult { networkCheckCompletion = onResult }
        guard network != .checking else { return }
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        network = .checking
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: .udp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.browser === browser else { return }
                switch state {
                case .ready: self.network = .unverified
                case .waiting(.dns(let error)), .failed(.dns(let error)):
                    self.network = error == kDNSServiceErr_PolicyDenied ? .blocked : .unavailable
                case .waiting, .failed: self.network = .unavailable
                default: return
                }
                let completion = self.networkCheckCompletion
                self.networkCheckCompletion = nil
                completion?(self.network)
            }
        }
        browser.start(queue: .main)
    }

    func open(_ pane: String) {
        let destination = pane == "LocalNetwork" ? "" : "?Privacy_\(pane)"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security\(destination)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct PermissionSteps: View {
    @ObservedObject var permissions: Permissions
    var host: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            permissionRows
            if host {
                DisclosureGroup("Screen Recording and unattended access") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("First, allow Screen Recording on this Mac. This lets SRA capture shared windows without a picker for each window. macOS may separately ask you to confirm direct screen access. Someone at this Mac must respond to system prompts or change permissions.")
                        Text("Capture requires a logged-in desktop session. After a FileVault restart, someone must log in first. A locked screen or a Mac without a display may prevent capture.")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                }
            }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            permissions.refresh()
        }
        .onAppear {
            permissions.refresh()
        }
    }

    private var permissionRows: some View {
        VStack(spacing: 0) {
            if host {
                row("Screen Recording", icon: "record.circle", detail: "Share an app window, not your entire desktop.",
                    status: permissions.screen ? "Allowed" : "Not granted", allowed: permissions.screen,
                    pane: "ScreenCapture", actionLabel: "Open System Settings for Screen Recording", prepare: {
                        if !permissions.screen { _ = CGRequestScreenCaptureAccess() }
                    })
                Divider().padding(.leading, 48)
                row("Accessibility", icon: "accessibility", detail: "Let your paired Mac control shared app windows.",
                    status: permissions.accessibility ? "Allowed" : "Not granted", allowed: permissions.accessibility,
                    pane: "Accessibility", actionLabel: "Open System Settings for Accessibility", prepare: {
                        if !permissions.accessibility {
                            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
                        }
                    })
                Divider().padding(.leading, 48)
            }
            row("Local Network", icon: "network", detail: networkDetail,
                status: permissions.networkLabel, allowed: false, pane: "LocalNetwork",
                actionLabel: "Open System Settings for Local Network",
                prepare: permissions.checkNetwork)
        }
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }

    private var networkDetail: LocalizedStringKey {
        if #available(macOS 15, *), permissions.network == .blocked {
            return "Allow SRA in System Settings › Privacy & Security › Local Network, then check again."
        }
        return "Allow access in the macOS prompt to find nearby Macs."
    }

    private func row(_ title: LocalizedStringKey, icon: String, detail: LocalizedStringKey,
                     status: LocalizedStringKey, allowed: Bool, pane: String, actionLabel: LocalizedStringKey,
                     prepare: @escaping () -> Void) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 27)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                Label(status, systemImage: allowed ? "checkmark.circle.fill" : "circle")
                    .font(.callout)
                    .foregroundStyle(allowed ? Color.green : Color.secondary)
                    .labelStyle(.titleOnly)
            }
            .accessibilityElement(children: .combine)
            .accessibilitySortPriority(1)
            Spacer()
            if pane == "LocalNetwork" && permissions.network == .unchecked {
                Button("Check Local Network", action: prepare)
            } else if pane != "LocalNetwork" {
                settingsButton(pane: pane, label: actionLabel, prepare: prepare)
            } else if #available(macOS 15, *) {
                settingsButton(pane: pane, label: actionLabel, prepare: prepare)
            } else {
                Text("No separate setting on macOS 14")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .accessibilityElement(children: .contain)
    }

    private func settingsButton(pane: String, label: LocalizedStringKey, prepare: @escaping () -> Void) -> some View {
        Button("Open System Settings") {
            prepare()
            permissions.open(pane)
        }
        .accessibilityLabel(label)
    }
}
