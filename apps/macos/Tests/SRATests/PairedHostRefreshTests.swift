import Combine
import CryptoKit
import XCTest
@testable import SRA

final class PairedHostRefreshTests: XCTestCase {
    func testLocalNetworkDenialDoesNotDisableAppCardsOnAnActiveNonLANRoute() {
        let blocked = Permissions.NetworkStatus.blocked
        XCTAssertTrue(blocked.allowsAppCards(on: .tailscale))
        XCTAssertTrue(blocked.allowsAppCards(on: .relay))
        XCTAssertTrue(blocked.allowsAppCards(on: .direct))
        XCTAssertFalse(blocked.allowsAppCards(on: .lan))
        XCTAssertFalse(blocked.allowsAppCards(on: nil))
        XCTAssertTrue(Permissions.NetworkStatus.unchecked.allowsAppCards(on: .lan))
    }

    func testAutomaticRouteIncludesRememberedEndpointButNotUnconfirmedDirectOrRelay() {
        let endpoint = "192.0.2.10:4242"
        let routes = NetworkAddresses(lan: nil, direct: ["192.0.2.20:4242"],
                                      allowsFallback: false, remembered: endpoint)
        XCTAssertTrue(routes.hasPath(relay: nil))
        XCTAssertEqual(routes.direct, [endpoint])
        XCTAssertEqual(NetworkAddresses(lan: nil, direct: [endpoint], remembered: endpoint).direct, [endpoint])
    }

    func testRefreshRoutesExcludeDiscoveredAndPrivateAddressesWhenLocalNetworkIsDenied() {
        let routes = NetworkAddresses(lan: "198.51.100.10:4242",
                                      direct: ["10.2.3.4:4242", "172.31.2.3:4242", "169.254.1.2:4242",
                                               "[fd00::1]:4242", "[fe80::1]:4242", "[::ffff:c0a8:101]:4242",
                                               "198.51.100.20:4242"],
                                      tailscale: "100.64.0.1:4242", remembered: "192.168.1.10:4242",
                                      allowsLocalNetwork: false)
        XCTAssertNil(routes.lan)
        XCTAssertEqual(routes.direct, ["198.51.100.20:4242"])
        XCTAssertEqual(routes.tailscale, "100.64.0.1:4242")
    }

    @MainActor
    func testDeniedLocalNetworkBlocksPrivateOnlyRefreshButAllowsTailscaleAndRelay() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let profile = "SRAPrivateRefresh-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: profile))
        let trust = try CoreTrust(profile: profile)
        defer {
            defaults.removePersistentDomain(forName: profile)
            try? FileManager.default.removeItem(at: trust.directory)
        }
        let publicKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        try trust.savePeers(Data((publicKey.map { String(format: "%02x", $0) }.joined() + "\n").utf8))
        let host = try XCTUnwrap(trust.trustedIDs.first)
        try trust.saveEndpoint("192.168.1.10:4242", for: host, authenticatedPeer: host)
        defaults.set([host: "100.64.0.1:4242"], forKey: "pairedTailscaleAddresses")
        var localTailscaleIPv4: String?
        let client = CoreSession(profile: profile, name: "Client", defaults: defaults,
                                 localTailscaleIPv4: { localTailscaleIPv4 })
        defer { client.start(role: nil, keepTrustWhenInactive: false) }
        client.start(role: .client, keepTrustWhenInactive: false)
        XCTAssertTrue(client.canRefreshConnection(to: host))
        XCTAssertFalse(client.canRefreshConnection(to: host, allowsLocalNetwork: false))
        XCTAssertEqual(client.refreshAction(for: host, network: .unchecked), .checkLocalNetwork)
        XCTAssertNil(client.refreshAction(for: host, network: .blocked))
        client.refreshConnection(to: RemoteDevice(id: host, name: "Test Host"), allowsLocalNetwork: false)
        XCTAssertNil(client.connecting)
        let device = RemoteDevice(id: host, name: "Test Host")
        var permissionResult: ((Permissions.NetworkStatus) -> Void)?
        client.refreshConnection(to: device, network: .unchecked) { permissionResult = $0 }
        XCTAssertNil(client.connecting)
        XCTAssertNil(client.error)
        try XCTUnwrap(permissionResult)(.blocked)
        XCTAssertNil(client.connecting)
        XCTAssertEqual(client.error, String(localized: "Local Network access is off. Allow SRA in System Settings › Privacy & Security › Local Network, then refresh the connection again."))
        localTailscaleIPv4 = "100.64.0.2"
        XCTAssertTrue(client.canRefreshConnection(to: host, allowsLocalNetwork: false))
        XCTAssertEqual(client.refreshAction(for: host, network: .unchecked), .retry(allowsLocalNetwork: true))
        localTailscaleIPv4 = nil
        let relay = try XCTUnwrap(RelayConfiguration(address: "192.0.2.10:4242", id: String(repeating: "a", count: 64)))
        XCTAssertTrue(client.applyRelay(relay))
        XCTAssertTrue(client.canRefreshConnection(to: host, allowsLocalNetwork: false))
        XCTAssertEqual(client.refreshAction(for: host, network: .unchecked), .retry(allowsLocalNetwork: true))
        XCTAssertEqual(client.refreshAction(for: host, network: .blocked), .retry(allowsLocalNetwork: false))
    }

    @MainActor
    func testOfflinePairedHostCanRefreshUsingOnlyARelay() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let profile = "SRARelayRefresh-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: profile))
        let trust = try CoreTrust(profile: profile)
        let client = CoreSession(profile: profile, name: "Client", defaults: defaults, localTailscaleIPv4: { nil })
        defer {
            client.start(role: nil, keepTrustWhenInactive: false)
            defaults.removePersistentDomain(forName: profile)
            try? FileManager.default.removeItem(at: trust.directory)
        }
        let publicKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        try trust.savePeers(Data((publicKey.map { String(format: "%02x", $0) }.joined() + "\n").utf8))
        let host = try XCTUnwrap(trust.trustedIDs.first)
        client.start(role: .client, keepTrustWhenInactive: false)
        XCTAssertTrue(client.devices.isEmpty)
        XCTAssertTrue(client.lastEndpoints.isEmpty)
        XCTAssertFalse(client.canRefreshConnection(to: host))
        let relay = try XCTUnwrap(RelayConfiguration(address: "192.0.2.10:4242", id: String(repeating: "a", count: 64)))
        XCTAssertTrue(client.applyRelay(relay))
        XCTAssertTrue(client.canRefreshConnection(to: host))
        let loopbackRelay = try XCTUnwrap(RelayConfiguration(address: "127.0.0.1:9", id: relay.id))
        XCTAssertTrue(client.applyRelay(loopbackRelay))
        client.refreshConnection(to: RemoteDevice(id: host, name: "Test Host"), network: .unchecked) { _ in
            XCTFail("A relay-only refresh must not check Local Network permission")
        }
        XCTAssertEqual(client.connecting, host)
    }

    @MainActor
    func testRefreshRetriesSavedEndpointOfflineAndKeepsOnlineSession() async throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let hostProfile = "SRARefreshHost-\(UUID())"
        let clientProfile = "SRARefreshClient-\(UUID())"
        let hostDefaults = try XCTUnwrap(UserDefaults(suiteName: hostProfile))
        let clientDefaults = try XCTUnwrap(UserDefaults(suiteName: clientProfile))
        let refreshProfile = "SRARefreshReloaded-\(UUID())"
        let refreshDefaults = try XCTUnwrap(UserDefaults(suiteName: refreshProfile))
        var hostTailscaleIPv4: String?
        let hostModel = AppModel(defaults: hostDefaults, profile: hostProfile, name: "Refresh Host",
                                 localTailscaleIPv4: { hostTailscaleIPv4 })
        let host = hostModel.core
        let client = CoreSession(profile: clientProfile, name: "Client", defaults: clientDefaults, localTailscaleIPv4: { nil })
        let reloaded = CoreSession(profile: clientProfile, name: "Client", defaults: refreshDefaults, localTailscaleIPv4: { nil })
        defer {
            reloaded.start(role: nil, keepTrustWhenInactive: false)
            client.start(role: nil, keepTrustWhenInactive: false)
            host.start(role: nil, keepTrustWhenInactive: false)
            for (profile, defaults) in [(hostProfile, hostDefaults), (clientProfile, clientDefaults), (refreshProfile, refreshDefaults)] {
                defaults.removePersistentDomain(forName: profile)
                if let directory = try? CoreTrust.storageDirectory(profile: profile) {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
        }

        host.start(role: .host, keepTrustWhenInactive: false)
        client.start(role: .client, keepTrustWhenInactive: false)
        try await eventually("Host is listening") { host.hostPort != nil }
        let hostID = try XCTUnwrap(host.deviceID)
        let port = try XCTUnwrap(host.hostPort)
        let endpoint = "127.0.0.1:\(port)"
        let device = RemoteDevice(id: hostID, name: "Refresh Host")
        client.connectManually(to: device, directAddress: endpoint)
        try await eventually("Both Macs show the pairing request") { client.prompt != nil && host.prompt != nil }
        client.answer(true)
        host.answer(true)
        try await eventually("Pairing stores the authenticated endpoint") { client.lastEndpoints[hostID] == endpoint }
        client.disconnect()
        try await eventually("Original session disconnects") { client.connected == nil && host.hostPeers.isEmpty }
        client.start(role: nil, keepTrustWhenInactive: false)

        reloaded.start(role: .client, keepTrustWhenInactive: false)
        XCTAssertNil(reloaded.directAddresses[hostID])
        XCTAssertTrue(reloaded.devices.isEmpty)
        XCTAssertEqual(reloaded.lastEndpoints[hostID], endpoint)
        XCTAssertTrue(reloaded.canRefreshConnection(to: hostID))
        reloaded.refreshConnection(to: device)
        try await eventually("Offline refresh connects to the remembered Host") { reloaded.connected == hostID }
        XCTAssertNil(reloaded.prompt)
        try await eventually("Initial catalog arrives") { reloaded.library.availablePeers.contains(hostID) }
        hostTailscaleIPv4 = "100.64.0.42"
        var transitions: [String?] = []
        let observer = reloaded.$connected.dropFirst().sink { transitions.append($0) }
        defer { observer.cancel() }
        XCTAssertTrue(reloaded.canRefreshConnection(to: hostID))
        XCTAssertTrue(reloaded.canRefreshConnection(to: hostID, allowsLocalNetwork: false))
        reloaded.refreshConnection(to: device, network: .unchecked) { _ in
            XCTFail("Refreshing an existing connection must not check Local Network permission")
        }
        try await eventually("Online refresh receives the updated authenticated catalog") {
            reloaded.tailscaleAddresses.endpoints[hostID] == "100.64.0.42:\(port)"
        }
        XCTAssertEqual(reloaded.connected, hostID)
        XCTAssertTrue(transitions.isEmpty)

        reloaded.forget(device)
        XCTAssertNil(reloaded.lastEndpoints[hostID])
        XCTAssertFalse(reloaded.canRefreshConnection(to: hostID))
        XCTAssertNil(try CoreTrust(profile: clientProfile).lastEndpoints[hostID])
    }

    @MainActor
    private func eventually(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        _ = try XCTUnwrap(condition() ? true : nil, message)
    }
}
