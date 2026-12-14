import AppKit
import SwiftUI

enum DeviceRole: String, CaseIterable, Identifiable {
    case both = "Host and Client"
    case host = "Host only"
    case client = "Client only"

    var id: Self { self }
    var hosts: Bool { self != .client }
    var connects: Bool { self != .host }
    var icon: String {
        switch self {
        case .both: "arrow.left.arrow.right"
        case .host: "macmini"
        case .client: "laptopcomputer"
        }
    }
    var detail: LocalizedStringKey {
        switch self {
        case .both: "Share apps and open apps from other Macs."
        case .host: "Share apps from this Mac with paired devices."
        case .client: "Open apps shared by another Mac."
        }
    }
}

enum SharingMode: String, CaseIterable, Identifiable {
    case selected = "Only selected apps"
    case all = "All apps"

    var id: Self { self }
}

struct InstalledApp: Identifiable {
    let id: String
    let name: String
    let url: URL

    var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }

    static func scan() -> [Self] {
        let fm = FileManager.default
        let directories = [
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/Applications"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        ]
        var apps: [String: Self] = [:]
        for directory in directories {
            guard let files = fm.enumerator(at: directory, includingPropertiesForKeys: [.isPackageKey],
                                           options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in files {
                if url.pathExtension == "app" {
                    files.skipDescendants()
                    guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                          bundle.executableURL != nil, id != Bundle.main.bundleIdentifier,
                          (bundle.object(forInfoDictionaryKey: "LSUIElement") as? NSNumber)?.boolValue != true
                    else { continue }
                    apps[id] = Self(id: id, name: fm.displayName(atPath: url.path), url: url)
                } else if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
                    files.skipDescendants()
                }
            }
        }
        return apps.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct HostPolicy {
    var mode: SharingMode = .selected
    var selected: Set<String> = []
    var openWindowPeers: Set<String> = []

    func shares(_ appID: String) -> Bool {
        mode == .all || selected.contains(appID)
    }

    func allowsOpenWindow(appID: String, authenticatedPeerID: String) -> Bool {
        shares(appID) && openWindowPeers.contains(authenticatedPeerID)
    }
}

struct RemoteDevice: Identifiable, Equatable {
    let id: String
    let name: String
}

struct RemoteApp: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: Data?
    let device: RemoteDevice
}

@MainActor
final class AppModel: ObservableObject {
    @Published var installed: [InstalledApp] = []
    @Published var devices: [RemoteDevice] = []
    @Published var applications: [RemoteApp] = []
    @Published var paired: [RemoteDevice] = []
    @Published var error: String?
    @Published var selected: Set<String> {
        didSet { defaults.set(selected.sorted(), forKey: "selectedApps") }
    }
    @Published var openWindowPeers: Set<String> {
        didSet { defaults.set(openWindowPeers.sorted(), forKey: "openWindowPeers") }
    }

    private let defaults = UserDefaults.standard
    private let discovery = BonjourDiscovery()

    var policy: HostPolicy {
        let mode = defaults.string(forKey: "sharingMode").flatMap(SharingMode.init(rawValue:)) ?? .selected
        return HostPolicy(mode: mode, selected: selected, openWindowPeers: openWindowPeers)
    }

    func trusts(_ peer: AuthenticatedPeer) -> Bool {
        let role = defaults.string(forKey: "role").flatMap(DeviceRole.init(rawValue:)) ?? .both
        return role.hosts && paired.contains { $0.id == peer.id }
    }

    init() {
        selected = Set(defaults.stringArray(forKey: "selectedApps") ?? [])
        openWindowPeers = Set(defaults.stringArray(forKey: "openWindowPeers") ?? [])
    }

    func reloadApps() {
        Task.detached {
            let apps = InstalledApp.scan()
            await MainActor.run { self.installed = apps }
        }
    }

    func discoverDevices(enabled: Bool) {
        if enabled {
            discovery.start { [weak self] devices in self?.devices = devices }
        } else {
            discovery.stop()
            devices = []
        }
    }
}
