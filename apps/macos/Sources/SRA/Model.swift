import AppKit
import CryptoKit
import SwiftUI

enum DeviceRole: String, CaseIterable, Identifiable {
    case both = "Host and Client"
    case host = "Host only"
    case client = "Client only"

    var id: Self { self }
    var hosts: Bool { self != .client }
    var connects: Bool { self != .host }
    func serviceRole(setupComplete: Bool, sharingPaused: Bool) -> Self? {
        guard setupComplete else { return nil }
        return hosts && sharingPaused ? (connects ? .client : nil) : self
    }

    var icon: String {
        switch self {
        case .both: "arrow.left.arrow.right"
        case .host: "macmini"
        case .client: "laptopcomputer"
        }
    }
    var detail: LocalizedStringKey {
        switch self {
        case .both: "Share apps and browse apps from other Macs."
        case .host: "Share apps from this Mac with paired devices."
        case .client: "Browse apps shared by another Mac."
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
    let bundleID: String
    let name: String
    let version: String?
    let url: URL

    let icon: NSImage

    var launchURL: URL? {
        guard url.resolvingSymlinksInPath() == url,
              let info = Self.metadata(at: url), info["CFBundleIdentifier"] as? String == bundleID,
              (info["LSUIElement"] as? NSNumber)?.boolValue != true,
              Self.hasExecutable(at: url, info: info) else { return nil }
        return url
    }

    static func scan(directories: [URL]? = nil) -> [Self] {
        let fm = FileManager.default
        let directories = directories ?? [
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications"),
            URL(fileURLWithPath: "/Applications"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        ]
        var apps: [String: Self] = [:]
        for directory in directories {
            guard let files = fm.enumerator(at: directory, includingPropertiesForKeys: [.isPackageKey],
                                           options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in files {
                if url.pathExtension.lowercased() == "app" {
                    files.skipDescendants()
                    let target = url.resolvingSymlinksInPath().standardizedFileURL
                    guard let info = metadata(at: target), let bundleID = info["CFBundleIdentifier"] as? String,
                          bundleID != Bundle.main.bundleIdentifier,
                          (info["LSUIElement"] as? NSNumber)?.boolValue != true,
                          hasExecutable(at: target, info: info)
                    else { continue }
                    let id = SHA256.hash(data: Data("\(bundleID)\u{0}\(target.path)".utf8))
                        .map { String(format: "%02x", $0) }.joined()
                    apps[id] = Self(id: id, bundleID: bundleID, name: fm.displayName(atPath: url.path),
                                    version: info["CFBundleShortVersionString"] as? String, url: target,
                                    icon: NSWorkspace.shared.icon(forFile: target.path))
                } else if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
                    files.skipDescendants()
                }
            }
        }
        return apps.values.sorted {
            let nameOrder = $0.name.localizedStandardCompare($1.name)
            return nameOrder == .orderedSame ? $0.url.path < $1.url.path : nameOrder == .orderedAscending
        }
    }

    private static func metadata(at url: URL) -> [String: Any]? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    private static func hasExecutable(at url: URL, info: [String: Any]) -> Bool {
        guard let name = info["CFBundleExecutable"] as? String,
              !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return false }
        let path = url.appendingPathComponent("Contents/MacOS").appendingPathComponent(name).path
        return FileManager.default.isExecutableFile(atPath: path)
    }

    static func availableSelection(_ selected: Set<String>, in apps: [Self]) -> Set<String> {
        selected.intersection(apps.map(\.id))
    }

    static func unavailableSelection(_ selected: Set<String>, in apps: [Self]) -> Set<String> {
        selected.subtracting(apps.map(\.id))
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

    func wireValue(for peer: String) -> [String: Any] {
        ["apps": mode == .all ? "open" as Any : ["selected": selected.sorted()],
         "allow_existing_windows": openWindowPeers.contains(peer)]
    }
}

struct RemoteDevice: Identifiable, Equatable {
    let id: String
    let name: String
}

struct RemoteApp: Identifiable, Equatable {
    struct LibraryID: Hashable {
        let device: String
        let app: String
    }

    let id: String
    let name: String
    let icon: Data?
    let device: RemoteDevice

    var libraryID: LibraryID { LibraryID(device: device.id, app: id) }

    static func catalog(from payload: [String: Any], device: RemoteDevice) -> [Self]? {
        guard payload["response"] as? Bool == true, let apps = payload["apps"] as? [[String: Any]] else {
            return nil
        }
        var seen: Set<String> = []
        return apps.compactMap { app in
            guard let id = (app["app"] as? [String: String])?["value"], !id.isEmpty,
                  let name = app["name"] as? String, !name.isEmpty, seen.insert(id).inserted else { return nil }
            var icon: Data?
            if let bytes = app["icon_png"] as? [NSNumber], !bytes.isEmpty, bytes.count <= 8192,
               bytes.allSatisfy({ (0...255).contains($0.intValue) && $0.doubleValue == Double($0.intValue) }) {
                icon = Data(bytes.map(\.uint8Value))
            }
            return Self(id: id, name: name, icon: icon, device: device)
        }
    }
}

struct RemoteAppLibrary: Equatable {
    private var catalogs: [String: [RemoteApp]] = [:]
    private(set) var availablePeers: Set<String> = []

    var devices: [RemoteDevice] { catalogs.values.compactMap { $0.first?.device } }
    var isEmpty: Bool { catalogs.isEmpty }

    mutating func replace(_ apps: [RemoteApp], for peer: String) {
        catalogs[peer] = apps.isEmpty ? nil : apps
        availablePeers.insert(peer)
    }

    mutating func markUnavailable(_ peer: String) {
        availablePeers.remove(peer)
    }

    mutating func retainPaired(_ peers: Set<String>) {
        catalogs = catalogs.filter { peers.contains($0.key) }
        availablePeers.formIntersection(peers)
    }

    func apps(for peer: String?, matching query: String = "") -> [RemoteApp] {
        let apps = peer.map { catalogs[$0] ?? [] } ?? catalogs.values.flatMap { $0 }
        return apps.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
            .sorted { lhs, rhs in
                let name = lhs.name.localizedStandardCompare(rhs.name)
                if name != .orderedSame { return name == .orderedAscending }
                let device = lhs.device.name.localizedStandardCompare(rhs.device.name)
                if device != .orderedSame { return device == .orderedAscending }
                if lhs.device.id != rhs.device.id { return lhs.device.id < rhs.device.id }
                return lhs.id < rhs.id
            }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var installed: [InstalledApp] = [] {
        didSet { rememberSelectedApps() }
    }
    @Published var sharing: SharingMode {
        didSet {
            defaults.set(sharing.rawValue, forKey: "sharingMode")
            core.updateHostPolicies()
        }
    }
    @Published var selected: Set<String> {
        didSet {
            defaults.set(selected.sorted(), forKey: "selectedApps")
            rememberSelectedApps()
            core.updateHostPolicies()
        }
    }
    @Published var openWindowPeers: Set<String> {
        didSet {
            defaults.set(openWindowPeers.sorted(), forKey: "openWindowPeers")
            core.updateHostPolicies()
        }
    }

    private let defaults: UserDefaults
    private var selectedAppNames: [String: String]
    let core: CoreSession
    private var scanTask: Task<Void, Never>?

    var policy: HostPolicy {
        HostPolicy(mode: sharing, selected: selected, openWindowPeers: openWindowPeers)
    }

    var unavailableSelections: [(id: String, name: String)] {
        InstalledApp.unavailableSelection(selected, in: installed).sorted().map { id in
            (id, selectedAppNames[id] ?? String(localized: "Application · \(String(id.prefix(8)))"))
        }
    }

    private func rememberSelectedApps() {
        var names = selectedAppNames.filter { selected.contains($0.key) }
        for app in installed where selected.contains(app.id) {
            names[app.id] = "\(app.name) · \(app.url.path)"
        }
        guard names != selectedAppNames else { return }
        selectedAppNames = names
        defaults.set(names, forKey: "selectedAppNames")
    }

    init(defaults: UserDefaults = .standard, profile: String = "default", name: String? = nil) {
        self.defaults = defaults
        var name = name ?? Host.current().localizedName ?? "Mac"
        while name.utf8.count > 120 { name.removeLast() }
        core = CoreSession(profile: profile, name: name.isEmpty ? "Mac" : name, defaults: defaults)
        sharing = defaults.string(forKey: "sharingMode").flatMap(SharingMode.init(rawValue:)) ?? .selected
        selected = Set(defaults.stringArray(forKey: "selectedApps") ?? [])
        selectedAppNames = defaults.dictionary(forKey: "selectedAppNames") as? [String: String] ?? [:]
        openWindowPeers = Set(defaults.stringArray(forKey: "openWindowPeers") ?? [])
        core.model = self
    }

    func reloadApps() {
        scanTask?.cancel()
        scanTask = Task.detached {
            let apps = InstalledApp.scan()
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.installed = apps
            }
        }
    }
}
