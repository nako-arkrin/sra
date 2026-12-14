import AppKit
import ScreenCaptureKit

struct AuthenticatedPeer {
    let id: String
}

struct SharedApplication: Codable, Equatable {
    let id: String
    let name: String
    let icon: Data?
}

struct SharedWindow: Codable, Equatable {
    let id: UInt32
    let title: String?
}

enum HostError: Error {
    case notAllowed
    case windowUnavailable
}

@MainActor
protocol HostBackend {
    func applications(for peer: AuthenticatedPeer) throws -> [SharedApplication]
    func launch(appID: String, for peer: AuthenticatedPeer) async throws
    func openWindows(appID: String, for peer: AuthenticatedPeer) async throws -> [SharedWindow]
    func captureOpenWindow(id: UInt32, appID: String, for peer: AuthenticatedPeer) async throws -> Data
}

@MainActor
final class MacHostBackend: HostBackend {
    private unowned let model: AppModel
    private let scan: () -> [InstalledApp]
    private var cachedIcons: [String: Data] = [:]

    init(model: AppModel, scan: @escaping () -> [InstalledApp] = { InstalledApp.scan() }) {
        self.model = model
        self.scan = scan
    }

    func request(_ operation: String, body: Data) async -> Data? {
        switch operation {
        case "capabilities", "windows": return Data("[]".utf8)
        case "remote_input_allowed": return Data("false".utf8)
        case "reset_input": return Data()
        case "apps":
            let scan = self.scan
            let existingIcons = cachedIcons
            let (catalog, icons) = await Task.detached {
                Self.catalog(from: scan(), existingIcons: existingIcons)
            }.value
            cachedIcons = icons
            return catalog
        default: return nil
        }
    }

    private nonisolated static func catalog(from snapshot: [InstalledApp], existingIcons: [String: Data]) -> (Data?, [String: Data]) {
        var icons: [String: Data] = [:]
        var iconBudget = 512 * 1024
        let catalog: [[String: Any]] = snapshot.compactMap { app in
            guard app.launchURL != nil else { return nil }
            var value: [String: Any] = ["app": ["value": app.id], "name": app.name]
            if let icon = existingIcons[app.id] ?? iconData(app.icon), icon.count <= 8192 {
                icons[app.id] = icon
                if icon.count <= iconBudget {
                    value["icon_png"] = [UInt8](icon)
                    iconBudget -= icon.count
                }
            }
            return value
        }
        return (try? JSONSerialization.data(withJSONObject: catalog), icons)
    }

    func applications(for peer: AuthenticatedPeer) throws -> [SharedApplication] {
        guard model.trusts(peer) else { throw HostError.notAllowed }
        return model.installed.filter { model.policy.shares($0.id) && $0.launchURL != nil }.map { app in
            SharedApplication(id: app.id, name: app.name, icon: Self.iconData(app.icon))
        }
    }

    func launch(appID: String, for peer: AuthenticatedPeer) async throws {
        guard model.trusts(peer), model.policy.shares(appID),
              let url = model.installed.first(where: { $0.id == appID })?.launchURL else {
            throw HostError.notAllowed
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    func openWindows(appID: String, for peer: AuthenticatedPeer) async throws -> [SharedWindow] {
        try await permittedWindows(appID: appID, peer: peer).map {
            SharedWindow(id: $0.windowID, title: $0.title)
        }
    }

    func captureOpenWindow(id: UInt32, appID: String, for peer: AuthenticatedPeer) async throws -> Data {
        let windows = try await permittedWindows(appID: appID, peer: peer)
        guard let window = windows.first(where: { $0.windowID == id }) else {
            throw HostError.windowUnavailable
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = max(1, min(2560, Int(filter.contentRect.width * scale)))
        configuration.height = max(1, min(1600, Int(filter.contentRect.height * scale)))
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try requireWindowAccess(appID: appID, peer: peer)
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw HostError.windowUnavailable
        }
        return data
    }

    private func permittedWindows(appID: String, peer: AuthenticatedPeer) async throws -> [SCWindow] {
        try requireWindowAccess(appID: appID, peer: peer)
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        try requireWindowAccess(appID: appID, peer: peer)
        guard let app = model.installed.first(where: { $0.id == appID }) else { return [] }
        return content.windows.filter { window in
            guard let owner = window.owningApplication, owner.bundleIdentifier == app.bundleID else { return false }
            return NSRunningApplication(processIdentifier: owner.processID)?.bundleURL?.resolvingSymlinksInPath() == app.url
        }
    }

    private func requireWindowAccess(appID: String, peer: AuthenticatedPeer) throws {
        guard model.trusts(peer),
              model.installed.first(where: { $0.id == appID })?.launchURL != nil,
              model.policy.allowsOpenWindow(appID: appID, authenticatedPeerID: peer.id) else {
            throw HostError.notAllowed
        }
    }

    private nonisolated static func iconData(_ icon: NSImage) -> Data? {
        var rect = NSRect(x: 0, y: 0, width: 40, height: 40)
        guard let image = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        context.cgContext.draw(image, in: rect)
        return bitmap.representation(using: .png, properties: [:])
    }
}
