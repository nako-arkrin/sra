import AppKit
import ApplicationServices
import Network
import SwiftUI

@MainActor
final class Permissions: ObservableObject {
    static let serviceType = "_sra._tcp"

    enum NetworkStatus {
        case unchecked, checking, available, blocked, unavailable
    }

    @Published private(set) var screen = false
    @Published private(set) var accessibility = false
    @Published private(set) var network: NetworkStatus = .unchecked
    private var browser: NWBrowser?

    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }

    func checkNetwork() {
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        network = .checking
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: .tcp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.browser === browser else { return }
                switch state {
                case .ready: self.network = .available
                case .waiting(.dns(let error)), .failed(.dns(let error)):
                    self.network = error == kDNSServiceErr_PolicyDenied ? .blocked : .unavailable
                case .waiting, .failed: self.network = .unavailable
                default: break
                }
            }
        }
        browser.start(queue: .main)
    }

    func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct PermissionSteps: View {
    @ObservedObject var permissions: Permissions
    var host: Bool

    var body: some View {
        VStack(spacing: 0) {
            if host {
                row("Screen Recording", icon: "record.circle", detail: "Share an app window, not your entire desktop.",
                    status: permissions.screen ? "Allowed" : "Not granted", allowed: permissions.screen,
                    pane: "ScreenCapture", prepare: {
                        if !permissions.screen { _ = CGRequestScreenCaptureAccess() }
                    })
                Divider().padding(.leading, 48)
                row("Accessibility", icon: "accessibility", detail: "Let your paired Mac control shared app windows.",
                    status: permissions.accessibility ? "Allowed" : "Not granted", allowed: permissions.accessibility,
                    pane: "Accessibility", prepare: {
                        if !permissions.accessibility {
                            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
                        }
                    })
                Divider().padding(.leading, 48)
            }
            row("Local Network", icon: "network", detail: "Find and connect to nearby Macs on your network.",
                status: networkLabel, allowed: permissions.network == .available, pane: "LocalNetwork",
                prepare: permissions.checkNetwork)
        }
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            permissions.refresh()
        }
        .onAppear {
            permissions.refresh()
            if permissions.network == .unchecked { permissions.checkNetwork() }
        }
    }

    private var networkLabel: LocalizedStringKey {
        switch permissions.network {
        case .unchecked: "Not checked"
        case .checking: "Checking…"
        case .available: "Browsing"
        case .blocked: "Blocked"
        case .unavailable: "Unavailable"
        }
    }

    private func row(_ title: LocalizedStringKey, icon: String, detail: LocalizedStringKey,
                     status: LocalizedStringKey, allowed: Bool, pane: String,
                     prepare: @escaping () -> Void) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 27)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                Label(status, systemImage: allowed ? "checkmark.circle.fill" : "circle")
                    .font(.caption)
                    .foregroundStyle(allowed ? Color.green : Color.secondary)
            }
            Spacer()
            if pane != "LocalNetwork" {
                settingsButton(pane: pane, prepare: prepare)
            } else if #available(macOS 15, *) {
                settingsButton(pane: pane, prepare: prepare)
            } else {
                Text("No separate setting on macOS 14")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    private func settingsButton(pane: String, prepare: @escaping () -> Void) -> some View {
        Button("Open System Settings") {
            prepare()
            permissions.open(pane)
        }
    }
}
