#if DEBUG || SRA_EXPERIMENTAL_TRIAL
import AppKit
import CryptoKit

struct ProxyMessage: Codable {
    enum Kind: String, Codable { case open, close, frame, input, minimize, restore, resize, dropFiles }
    let kind: Kind
    let id: UInt64
    var surface: RemoteSurface?
    var input: RemoteInput?
    var fileDrop: RemoteFileDrop?
    var width: Int?
    var height: Int?
}

final class ProxyChannel: @unchecked Sendable {
    private let input: FileHandle
    private let output: FileHandle
    private let reader = DispatchQueue(label: "sra.proxy.read")
    private let writer = DispatchQueue(label: "sra.proxy.write")
    private let frames = RemoteFrameInbox()

    init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
    }

    static func pair() throws -> (FileHandle, FileHandle) {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let local = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        var enabled: Int32 = 1
        for fd in sockets {
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        return (local, child)
    }

    func start(receive: @escaping @MainActor (ProxyMessage, Data) -> Void, ended: @escaping @MainActor () -> Void) {
        reader.async {
            while let (message, data) = try? self.read() {
                DispatchQueue.main.async { receive(message, data) }
            }
            DispatchQueue.main.async { ended() }
        }
    }

    func send(_ message: ProxyMessage) {
        writer.async { try? self.write(message, data: Data()) }
    }

    func display(_ frame: RemoteFrameInbox.Frame, id: UInt64) {
        guard frames.append(window: id, frame: frame) else { return }
        writer.async {
            for (id, frame) in self.frames.drain() {
                try? self.write(.init(kind: .frame, id: id, width: frame.width, height: frame.height), data: frame.bytes)
            }
        }
    }

    func disconnect() {
        shutdown(input.fileDescriptor, SHUT_RDWR)
    }

    private func write(_ message: ProxyMessage, data: Data) throws {
        let metadata = try JSONEncoder().encode(message)
        try output.write(contentsOf: [UInt32(metadata.count).bigEndian].withUnsafeBytes { Data($0) })
        try output.write(contentsOf: metadata)
        if !data.isEmpty { try output.write(contentsOf: data) }
    }

    private func readExactly(_ count: Int) throws -> Data? {
        var data = Data()
        while data.count < count {
            guard let block = try input.read(upToCount: count - data.count), !block.isEmpty else { return nil }
            data.append(block)
        }
        return data
    }

    private func read() throws -> (ProxyMessage, Data)? {
        guard let header = try readExactly(4) else { return nil }
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...65536).contains(count), let metadata = try readExactly(count) else { return nil }
        let message = try JSONDecoder().decode(ProxyMessage.self, from: metadata)
        guard message.kind == .frame else { return (message, Data()) }
        guard let w = message.width, let h = message.height, (1...4096).contains(w), (1...2160).contains(h),
              let frame = try readExactly(w * h * 4) else { return nil }
        return (message, frame)
    }
}

@MainActor
final class RemoteProxy {
    let process: Process
    let channel: ProxyChannel

    init(app: RemoteApp, receive: @escaping @MainActor (ProxyMessage) -> Void, ended: @escaping @MainActor () -> Void) throws {
        guard let source = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        let identity = SHA256.hash(data: Data("\(app.device.id)\u{0}\(app.id)".utf8)).map { String(format: "%02x", $0) }.joined()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SRA-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let disallowed = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let name = String(String.UnicodeScalarView(app.name.unicodeScalars.filter { !disallowed.contains($0) }.prefix(55)))
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let bundle = root.appendingPathComponent("\(name.isEmpty ? "Remote App" : name).app")
        let contents = bundle.appendingPathComponent("Contents")
        let binaries = contents.appendingPathComponent("MacOS")
        let binary = binaries.appendingPathComponent("SRAProxy")
        do {
            try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: binary)
            var info: [String: Any] = [
                "CFBundleIdentifier": "io.github.nako-arkrin.sra.proxy.\(identity)",
                "CFBundleName": app.name,
                "CFBundleDisplayName": app.name,
                "CFBundleExecutable": "SRAProxy",
                "CFBundlePackageType": "APPL",
                "CFBundleVersion": "1"
            ]
            if !app.fileExtensions.isEmpty || !app.contentTypes.isEmpty {
                var docType: [String: Any] = [
                    "CFBundleTypeName": "\(app.name) Document",
                    "CFBundleTypeRole": "Editor",
                    "LSHandlerRank": "Alternate",
                ]
                if !app.fileExtensions.isEmpty {
                    docType["CFBundleTypeExtensions"] = app.fileExtensions
                }
                if !app.contentTypes.isEmpty {
                    docType["LSItemContentTypes"] = app.contentTypes
                }
                info["CFBundleDocumentTypes"] = [docType]
            }
            if let icon = app.icon, let image = NSImage(data: icon),
               let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
               let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                image.draw(in: NSRect(x: 0, y: 0, width: 128, height: 128))
                NSGraphicsContext.restoreGraphicsState()
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    let resources = contents.appendingPathComponent("Resources")
                    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: false)
                    var icns = Data("icns".utf8)
                    icns.append(contentsOf: [UInt32(png.count + 16).bigEndian].withUnsafeBytes { Data($0) })
                    icns.append(contentsOf: "ic07".utf8)
                    icns.append(contentsOf: [UInt32(png.count + 8).bigEndian].withUnsafeBytes { Data($0) })
                    icns.append(png)
                    try icns.write(to: resources.appendingPathComponent("Remote.icns"))
                    info["CFBundleIconFile"] = "Remote.icns"
                }
            }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            let signer = Process()
            signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signer.arguments = ["--force", "--sign", "-", bundle.path]
            signer.standardError = FileHandle.nullDevice
            try signer.run()
            signer.waitUntilExit()
            guard signer.terminationStatus == 0 else { throw CocoaError(.executableLoad) }

            let (local, child) = try ProxyChannel.pair()
            channel = ProxyChannel(input: local, output: local)
            process = Process()
            process.executableURL = binary
            process.arguments = ["--sra-proxy-helper"]
            process.standardInput = child
            process.standardOutput = child
            let channel = self.channel
            process.terminationHandler = { _ in
                channel.disconnect()
                try? FileManager.default.removeItem(at: root)
            }
            try process.run()
            try? child.close()
            channel.start(receive: { message, _ in receive(message) }, ended: ended)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func stop() { channel.disconnect() }
}

@MainActor
private final class RemoteProxyAppDelegate: NSObject, NSApplicationDelegate {
    let channel: ProxyChannel

    init(channel: ProxyChannel) {
        self.channel = channel
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let paths = RemoteFileDrop.regularFilePaths(from: urls)
        guard !paths.isEmpty else { return }
        let drop = RemoteFileDrop(window: WireID(value: 0), paths: paths, x: 0.5, y: 0.5)
        channel.send(.init(kind: .dropFiles, id: 0, fileDrop: drop))
    }
}

@MainActor
enum RemoteProxyHelper {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let submenu = NSMenu()
        submenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = submenu
        menu.addItem(appItem)
        app.mainMenu = menu
        let channel = ProxyChannel(input: .standardInput, output: .standardOutput)
        let delegate = RemoteProxyAppDelegate(channel: channel)
        app.delegate = delegate
        var windows: [UInt64: RemoteWindow] = [:]
        channel.start { message, data in
            switch message.kind {
            case .open:
                guard let surface = message.surface, surface.id == message.id, windows[surface.id] == nil else { return }
                let window = RemoteWindow(surface: surface, deliver: { input in
                    channel.send(.init(kind: .input, id: surface.id, input: input))
                }, onDropFiles: { drop in
                    channel.send(.init(kind: .dropFiles, id: surface.id, fileDrop: drop))
                })
                window.didClose = {
                    windows.removeValue(forKey: surface.id)
                    channel.send(.init(kind: .close, id: surface.id))
                }
                window.didSetMinimized = { minimized in
                    channel.send(.init(kind: minimized ? .minimize : .restore, id: surface.id))
                }
                windows[surface.id] = window
                window.showWindow(nil)
                window.window?.makeKeyAndOrderFront(nil)
                app.activate()
            case .close:
                let window = windows.removeValue(forKey: message.id)
                window?.didClose = nil
                window?.close()
            case .frame:
                guard let w = message.width, let h = message.height else { return }
                windows[message.id]?.display(data, width: w, height: h)
            case .resize:
                guard let w = message.width, let h = message.height else { return }
                windows[message.id]?.resize(.init(width: w, height: h))
            default: break
            }
        } ended: { app.terminate(nil) }
        app.run()
    }
}
#endif
