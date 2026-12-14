import Foundation
import Network

@MainActor
protocol RemoteSession {
    func pair(with device: RemoteDevice) async throws
    func applications(on device: RemoteDevice) async throws -> [SharedApplication]
    func launch(appID: String, on device: RemoteDevice) async throws
    func openWindows(appID: String, on device: RemoteDevice) async throws -> [SharedWindow]
    func captureOpenWindow(id: UInt32, appID: String, on device: RemoteDevice) async throws -> Data
}

@MainActor
final class BonjourDiscovery {
    private var browser: NWBrowser?

    func start(onChange: @escaping @MainActor ([RemoteDevice]) -> Void) {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: Permissions.serviceType, domain: "local."), using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let devices = results.compactMap { result -> RemoteDevice? in
                guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: nil)
                return RemoteDevice(id: endpoint.debugDescription, name: name)
            }
            let unique = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            Task { @MainActor in
                guard self?.browser === browser else { return }
                onChange(unique.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
            }
        }
        browser.start(queue: .main)
    }

    func stop() {
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
    }
}
