import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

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
    let fileExtensions: [String]
    let contentTypes: [String]

    init(
        id: String,
        bundleID: String,
        name: String,
        version: String?,
        url: URL,
        icon: NSImage,
        fileExtensions: [String] = [],
        contentTypes: [String] = []
    ) {
        self.id = id
        self.bundleID = bundleID
        self.name = name
        self.version = version
        self.url = url
        self.icon = icon
        self.fileExtensions = fileExtensions
        self.contentTypes = contentTypes
    }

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
                    let types = documentTypes(from: info)
                    apps[id] = Self(id: id, bundleID: bundleID, name: fm.displayName(atPath: url.path),
                                    version: info["CFBundleShortVersionString"] as? String, url: target,
                                    icon: NSWorkspace.shared.icon(forFile: target.path),
                                    fileExtensions: types.extensions, contentTypes: types.contentTypes)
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

    static func documentTypes(from info: [String: Any]) -> (extensions: [String], contentTypes: [String]) {
        guard let types = info["CFBundleDocumentTypes"] as? [[String: Any]] else {
            return ([], [])
        }
        var extensions: Set<String> = []
        var contentTypes: Set<String> = []
        for entry in types {
            if let rawExts = entry["CFBundleTypeExtensions"] as? [String] {
                for raw in rawExts {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        .lowercased()
                    if !trimmed.isEmpty && trimmed.count <= 32 {
                        extensions.insert(trimmed)
                    }
                }
            }
            if let rawUTIs = entry["LSItemContentTypes"] as? [String] {
                for raw in rawUTIs {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !trimmed.isEmpty && trimmed.count <= 128 {
                        contentTypes.insert(trimmed)
                    }
                }
            }
        }
        return (Array(extensions.sorted().prefix(64)), Array(contentTypes.sorted().prefix(64)))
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
    var allInstalledAppIDs: Set<String> = []
    var openWindowPeers: Set<String> = []
    var fileSharingPeers: Set<String> = []
    var remoteDesktopPeers: Set<String> = []

    func shares(_ appID: String) -> Bool {
        if appID == RemoteApp.remoteDesktopID {
            return !remoteDesktopPeers.isEmpty
        }
        return mode == .all || selected.contains(appID)
    }

    func allowsRemoteDesktop(for authenticatedPeerID: String) -> Bool {
        remoteDesktopPeers.contains(authenticatedPeerID)
    }

    func allowsOpenWindow(appID: String, authenticatedPeerID: String) -> Bool {
        shares(appID) && openWindowPeers.contains(authenticatedPeerID)
    }

    func allowsFiles(for authenticatedPeerID: String) -> Bool {
        fileSharingPeers.contains(authenticatedPeerID)
    }

    func wireValue(for peer: String) -> [String: Any] {
        let appsValue: Any
        if mode == .all {
            if remoteDesktopPeers.isEmpty || remoteDesktopPeers.contains(peer) {
                appsValue = "open"
            } else {
                let withoutDesktop = allInstalledAppIDs.union(selected).subtracting([RemoteApp.remoteDesktopID])
                appsValue = ["selected": withoutDesktop.sorted()]
            }
        } else {
            var allowed = selected
            if remoteDesktopPeers.contains(peer) {
                allowed.insert(RemoteApp.remoteDesktopID)
            } else {
                allowed.remove(RemoteApp.remoteDesktopID)
            }
            appsValue = ["selected": allowed.sorted()]
        }
        return ["apps": appsValue,
                "allow_existing_windows": openWindowPeers.contains(peer),
                "clipboard": true,
                "files": fileSharingPeers.contains(peer)]
    }
}

struct RemoteDevice: Identifiable, Equatable {
    let id: String
    let name: String
}

struct RemoteApp: Identifiable, Equatable {
    static let remoteDesktopID = "io.github.nako-arkrin.sra.remote-desktop"

    struct LibraryID: Hashable {
        let device: String
        let app: String
    }

    let id: String
    let name: String
    let icon: Data?
    let device: RemoteDevice
    let fileExtensions: [String]
    let contentTypes: [String]

    var isRemoteDesktop: Bool { id == Self.remoteDesktopID }

    init(
        id: String,
        name: String,
        icon: Data?,
        device: RemoteDevice,
        fileExtensions: [String] = [],
        contentTypes: [String] = []
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.device = device
        self.fileExtensions = fileExtensions
        self.contentTypes = contentTypes
    }

    func supportsFile(extension rawExtension: String, contentType: UTType? = nil) -> Bool {
        let ext = rawExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        if fileExtensions.contains("*") || (!ext.isEmpty && fileExtensions.contains(ext)) {
            return true
        }
        let resolvedType = contentType ?? (!ext.isEmpty ? UTType(filenameExtension: ext) : nil)
        for identifier in contentTypes {
            if identifier == "public.item" || identifier == "public.data" {
                return true
            }
            if let resolvedType, let declared = UTType(identifier), resolvedType.conforms(to: declared) {
                return true
            }
        }
        return false
    }

    func supportsFile(at url: URL) -> Bool {
        let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        return supportsFile(extension: url.pathExtension, contentType: contentType)
    }

    static func partitionApps(for url: URL, from apps: [Self]) -> (recommended: [Self], other: [Self]) {
        var recommended: [Self] = []
        var other: [Self] = []
        for app in apps where !app.isRemoteDesktop {
            if app.supportsFile(at: url) {
                recommended.append(app)
            } else {
                other.append(app)
            }
        }
        return (recommended, other)
    }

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
            if let bytes = app["icon_png"] as? [NSNumber], !bytes.isEmpty, bytes.count <= 16384,
               bytes.allSatisfy({ (0...255).contains($0.intValue) && $0.doubleValue == Double($0.intValue) }) {
                icon = Data(bytes.map(\.uint8Value))
            }
            let fileExtensions = (app["file_extensions"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
                .filter { !$0.isEmpty }
            let contentTypes = (app["content_types"] as? [String] ?? [])
                .map { $0.lowercased() }
                .filter { !$0.isEmpty }
            return Self(
                id: id,
                name: name,
                icon: icon,
                device: device,
                fileExtensions: fileExtensions,
                contentTypes: contentTypes
            )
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
                if lhs.isRemoteDesktop != rhs.isRemoteDesktop { return lhs.isRemoteDesktop }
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
        didSet {
            rememberSelectedApps()
            core.updateHostPolicies()
        }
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
    @Published var fileSharingPeers: Set<String> {
        didSet {
            defaults.set(fileSharingPeers.sorted(), forKey: "fileSharingPeers")
            core.updateHostPolicies()
        }
    }
    @Published var remoteDesktopPeers: Set<String> {
        didSet {
            defaults.set(remoteDesktopPeers.sorted(), forKey: "remoteDesktopPeers")
            core.updateHostPolicies()
        }
    }

    private let defaults: UserDefaults
    private var selectedAppNames: [String: String]
    let core: CoreSession
    private var scanTask: Task<Void, Never>?

    var policy: HostPolicy {
        HostPolicy(
            mode: sharing,
            selected: selected,
            allInstalledAppIDs: Set(installed.map(\.id)),
            openWindowPeers: openWindowPeers,
            fileSharingPeers: fileSharingPeers,
            remoteDesktopPeers: remoteDesktopPeers
        )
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

    init(defaults: UserDefaults = .standard, profile: String = "default", name: String? = nil,
         localTailscaleIPv4: @escaping () -> String? = Tailscale.localIPv4) {
        self.defaults = defaults
        var name = name ?? Host.current().localizedName ?? "Mac"
        while name.utf8.count > 120 { name.removeLast() }
        core = CoreSession(profile: profile, name: name.isEmpty ? "Mac" : name, defaults: defaults,
                           localTailscaleIPv4: localTailscaleIPv4)
        sharing = defaults.string(forKey: "sharingMode").flatMap(SharingMode.init(rawValue:)) ?? .selected
        selected = Set(defaults.stringArray(forKey: "selectedApps") ?? [])
        selectedAppNames = defaults.dictionary(forKey: "selectedAppNames") as? [String: String] ?? [:]
        openWindowPeers = Set(defaults.stringArray(forKey: "openWindowPeers") ?? [])
        fileSharingPeers = Set(defaults.stringArray(forKey: "fileSharingPeers") ?? [])
        remoteDesktopPeers = Set(defaults.stringArray(forKey: "remoteDesktopPeers") ?? [])
        core.model = self
    }

    func syncInstalledFromCatalogIfNeeded(_ snapshot: [InstalledApp]) {
        if Set(installed.map(\.id)) != Set(snapshot.map(\.id)) {
            installed = snapshot
        }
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
