import AppKit
import SwiftUI

struct SharedFolder: Identifiable, Encodable, Equatable {
    let path: String
    let name: String
    var writable = false
    var id: String { path }

    init?(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard url.isFileURL else { return nil }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let components = resolved.pathComponents
        let userPath = home.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let inHome = components.starts(with: userPath) && components.count > userPath.count
        let onVolume = components.starts(with: ["/", "Volumes"]) && components.count > 3
        guard (inHome || onVolume), !components.contains(where: { $0.hasPrefix(".") }),
              !resolved.lastPathComponent.contains(":"),
              !(inHome && components[userPath.count].lowercased() == "library") else {
            return nil
        }
        self.path = resolved.path
        self.name = resolved.lastPathComponent
    }
}

struct SharedFolderSettings: View {
    @ObservedObject var core: CoreSession
    let peer: String
    @State private var failure = false
    private var folders: [SharedFolder] { core.sharedFolders[peer] ?? [] }

    var body: some View {
        Divider()
        Toggle("Share folders in Finder", isOn: Binding(get: { !folders.isEmpty }, set: { enabled in
            if enabled { choose() } else { save([]) }
        }))
        .disabled(!core.hosting)
        if !folders.isEmpty {
            ForEach(folders) { folder in
                HStack {
                    Label(folder.name, systemImage: "folder")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(folder.path)
                    Spacer()
                    Picker("Access", selection: Binding(get: { folder.writable }, set: { writable in
                        var next = folders
                        if let index = next.firstIndex(where: { $0.id == folder.id }) {
                            next[index].writable = writable
                            save(next)
                        }
                    })) {
                        Text("Read only").tag(false)
                        Text("Read, write and delete").tag(true)
                    }.labelsHidden().fixedSize()
                    Button { save(folders.filter { $0.id != folder.id }) } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.borderless).help("Stop sharing this folder")
                }
            }
            Button("Add Folder…") { choose() }.disabled(folders.count >= 16)
        }
        Text("Only this paired Mac can mount the folders. Access starts read-only and lasts until you turn it off or stop hosting. Changing access remounts the drive.")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .alert("Can't share this folder", isPresented: $failure) {
                Button("OK") {}
            } message: {
                Text("Choose a visible folder inside your home folder or an external volume. Avoid Library, duplicate names and overlapping folders.")
            }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let folder = SharedFolder(url), !folders.contains(where: {
            $0.name.localizedCaseInsensitiveCompare(folder.name) == .orderedSame ||
            $0.path.hasPrefix(folder.path + "/") || folder.path.hasPrefix($0.path + "/")
        }) else { failure = true; return }
        save(folders + [folder])
    }

    private func save(_ next: [SharedFolder]) {
        if !core.setSharedFolders(next, for: peer) { failure = true }
    }
}

@MainActor
final class SharedDriveMount: ObservableObject {
    private static let queue = DispatchQueue(label: "sra.finder.mount", qos: .utility)
    private let work = DispatchGroup()
    @Published private(set) var volume: URL?
    @Published private(set) var available = false
    @Published private(set) var mounting = false
    @Published private(set) var failed = false
    private var endpoint: String?
    private var name = ""
    private var generation = UUID()
    private var observer: NSObjectProtocol?

    nonisolated static func validEndpoint(_ raw: String) -> Bool {
        guard let parts = URLComponents(string: raw), let port = parts.port, (1...65535).contains(port) else { return false }
        return raw.range(of: #"^http://127\.0\.0\.1:[0-9]{1,5}/[a-f0-9]{32}/$"#, options: .regularExpression) != nil
    }

    func update(_ raw: String?, name: String = "") {
        guard let raw, Self.validEndpoint(raw) else { stop(); return }
        guard raw != endpoint else { return }
        stop()
        endpoint = raw
        self.name = name
        available = true
        mount()
    }

    func mount() {
        guard let endpoint, !mounting, volume == nil else { return }
        mounting = true
        failed = false
        let title = "SRA · " + String(name.filter { !$0.isNewline && $0 != "/" && $0 != ":" }.prefix(48))
        let ticket = generation
        let pending = work
        pending.enter()
        Self.queue.async { [weak self] in
            let url = Self.attach(endpoint, title: title)
            DispatchQueue.main.async {
                defer { pending.leave() }
                guard let self, self.generation == ticket else {
                    if let url { Self.queue.async(group: pending) { Self.detach(url) } }
                    return
                }
                self.mounting = false
                self.failed = url == nil
                self.volume = url
                if let url {
                    self.observer = NSWorkspace.shared.notificationCenter.addObserver(
                        forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
                    ) { [weak self] notification in
                        guard let disk = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                              disk.standardizedFileURL.path == url.standardizedFileURL.path else { return }
                        Task { @MainActor in
                            guard let self, self.volume == url else { return }
                            self.eject()
                        }
                    }
                }
            }
        }
    }

    func eject() {
        generation = UUID()
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
        if let volume { Self.queue.async(group: work) { Self.detach(volume) } }
        volume = nil
        mounting = false
        failed = false
    }

    var busy: Bool { work.wait(timeout: .now()) == .timedOut }

    func stop() {
        endpoint = nil
        available = false
        eject()
    }

    nonisolated static func attach(_ endpoint: String, title: String) -> URL? {
        guard validEndpoint(endpoint) else { return nil }
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("SRA-Drive-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(dir.path, 0o700) == 0 else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/mount_webdav")
        process.arguments = ["-S", "-o", "nodev,nosuid,noexec", "-v", title, endpoint, dir.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25) {
                if process.isRunning { process.terminate() }
            }
            process.waitUntilExit()
            if process.terminationStatus == 0 { return dir }
        } catch {}
        detach(dir)
        return nil
    }

    nonisolated static func detach(_ dir: URL) {
        // A stale mount point may still refer to the remote volume. Never
        // recursively remove its contents, even if Finder already ejected it.
        if unmount(dir.path, 0) != 0 { _ = unmount(dir.path, MNT_FORCE) }
        _ = rmdir(dir.path)
    }
}

struct SharedDriveButton: View {
    @ObservedObject var drive: SharedDriveMount
    var body: some View {
        if drive.available {
            if drive.mounting {
                ProgressView().controlSize(.small).help("Mounting shared folders…")
            } else if let volume = drive.volume {
                Button { NSWorkspace.shared.open(volume) } label: {
                    Label("Open in Finder", systemImage: "externaldrive.connected.to.line.below")
                }
                Button { drive.eject() } label: { Image(systemName: "eject") }.help("Eject shared drive")
            } else {
                Button { drive.mount() } label: {
                    Label(drive.failed ? "Retry Mount" : "Mount Shared Folders", systemImage: "externaldrive")
                }
            }
        }
    }
}
