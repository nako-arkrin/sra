import Combine
import CryptoKit
import XCTest
@testable import SRA

final class PairedHostRefreshTests: XCTestCase {
    func testLocalNetworkDenialDoesNotDisableAppCardsOnAnActiveNonLANRoute() {
        let blocked = Permissions.NetworkStatus.blocked
        XCTAssertTrue(blocked.allowsAppCards(on: .tailscale))
        XCTAssertTrue(blocked.allowsAppCards(on: .relay))
        XCTAssertTrue(blocked.allowsAppCards(on: .holePunch))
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
    func testLegacyTrustMigratesBeforeSharingAndReauthorizesAcrossRestarts() async throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let aProfile = "SRAMigrationA-\(UUID())"
        let bProfile = "SRAMigrationB-\(UUID())"
        let aDefaults = try XCTUnwrap(UserDefaults(suiteName: aProfile))
        let bDefaults = try XCTUnwrap(UserDefaults(suiteName: bProfile))
        let aTrust = try CoreTrust(profile: aProfile)
        let bTrust = try CoreTrust(profile: bProfile)
        let aModel = AppModel(defaults: aDefaults, profile: aProfile, name: "A", localTailscaleIPv4: { nil })
        let bModel = AppModel(defaults: bDefaults, profile: bProfile, name: "B", localTailscaleIPv4: { nil })
        let a = aModel.core
        let b = bModel.core
        defer {
            a.start(role: nil, keepTrustWhenInactive: false)
            b.start(role: nil, keepTrustWhenInactive: false)
            for (profile, defaults, trust) in [(aProfile, aDefaults, aTrust), (bProfile, bDefaults, bTrust)] {
                defaults.removePersistentDomain(forName: profile)
                try? FileManager.default.removeItem(at: trust.directory)
            }
        }

        func key(for trust: CoreTrust) throws -> String {
            try Curve25519.Signing.PrivateKey(rawRepresentation: trust.seed).publicKey.rawRepresentation
                .map { String(format: "%02x", $0) }.joined()
        }
        let aKey = try key(for: aTrust)
        let bKey = try key(for: bTrust)
        let aID = try XCTUnwrap(CoreTrust.peerIDs(Data(aKey.utf8)).first)
        let bID = try XCTUnwrap(CoreTrust.peerIDs(Data(bKey.utf8)).first)
        let aDevice = RemoteDevice(id: aID, name: "A")
        let bDevice = RemoteDevice(id: bID, name: "B")
        try aTrust.savePeers(Data("\(bKey)\n".utf8))
        try bTrust.savePeers(Data("in:\(aKey)\nout:\(aKey)\n".utf8))

        a.start(role: .both, keepTrustWhenInactive: false)
        try await eventually("First launch starts sharing after migration") { a.hostPort != nil }
        let migrated = try CoreTrust(profile: aProfile)
        XCTAssertEqual(migrated.seed, aTrust.seed)
        XCTAssertEqual(migrated.peers, Data("out:\(bKey)\n".utf8))
        let sealed = migrated.directory.appendingPathComponent("pairing.sealed")
        let migratedFile = try Data(contentsOf: sealed)
        a.start(role: nil, keepTrustWhenInactive: false)
        try await eventually("A releases its listening socket") { !a.isHostStopping }
        a.start(role: .both, keepTrustWhenInactive: false)
        try await eventually("Migrated A restarts") { a.hostPort != nil }
        let aPort = try XCTUnwrap(a.hostPort)
        XCTAssertEqual(a.deviceID, aID)
        XCTAssertEqual(try Data(contentsOf: sealed), migratedFile)
        XCTAssertTrue(a.pairedClients.isEmpty)

        b.start(role: .both, keepTrustWhenInactive: false)
        try await eventually("B starts sharing") { b.hostPort != nil }
        let bPort = try XCTUnwrap(b.hostPort)
        a.connectManually(to: bDevice, directAddress: "127.0.0.1:\(bPort)")
        try await eventually("Legacy outbound trust and explicit inbound trust still work") { a.connected == bID }
        XCTAssertNil(b.prompt)
        a.disconnect()
        try await eventually("A disconnects from B") { a.connected == nil && b.hostPeers.isEmpty }

        let currentAddress = "127.0.0.1:\(aPort)"
        b.connectManually(to: aDevice, directAddress: currentAddress)
        try await eventually("Trusted-only reverse connection is refused") { b.error != nil && b.connecting == nil }
        XCTAssertNil(a.prompt)
        XCTAssertNil(b.connected)
        XCTAssertNil(b.lastEndpoints[aID])
        XCTAssertTrue(b.canPairAgain(to: aID, directAddress: currentAddress))
        b.pairAgain(to: aDevice, directAddress: currentAddress)
        try await eventually("Explicit retry prompts A to approve") { a.prompt?.host == true && b.prompt?.host == false }
        XCTAssertEqual(a.prompt?.code, b.prompt?.code)
        XCTAssertNil(b.lastEndpoints[aID])
        a.answer(false)
        try await eventually("Declined retry disconnects") { b.connecting == nil }

        b.start(role: nil, keepTrustWhenInactive: false)
        try await eventually("B releases its listening socket") { !b.isHostStopping }
        let bStorage = try CoreTrust(profile: bProfile)
        try bStorage.saveEndpoint(currentAddress, for: aID, authenticatedPeer: aID)
        b.start(role: .client, keepTrustWhenInactive: false)
        XCTAssertTrue(b.devices.isEmpty)
        XCTAssertEqual(b.lastEndpoints[aID], currentAddress)
        let staleAddress = "127.0.0.1:1"
        b.pairAgain(to: aDevice, directAddress: staleAddress)
        try await eventually("Stale override falls back to the authenticated saved address") {
            a.prompt?.host == true && b.prompt?.host == false
        }
        a.answer(true)
        try await eventually("A's local approval permits the session") { b.connected == aID }
        XCTAssertEqual(b.lastEndpoints[aID], currentAddress)
        XCTAssertNil(b.directAddresses[aID])
        b.disconnect()
        try await eventually("B disconnects before A restarts") { b.connected == nil && a.hostPeers.isEmpty }

        a.start(role: nil, keepTrustWhenInactive: false)
        try await eventually("A releases its listening socket again") { !a.isHostStopping }
        a.start(role: .both, keepTrustWhenInactive: false)
        try await eventually("A restarts after approval") { a.hostPort != nil }
        XCTAssertEqual(a.deviceID, aID)
        XCTAssertTrue(a.pairedClients.contains { $0.id == bID })
        b.connectManually(to: aDevice, directAddress: "127.0.0.1:\(try XCTUnwrap(a.hostPort))")
        try await eventually("New inbound grant survives a restart") { b.connected == aID }
        XCTAssertNil(a.prompt)
    }

    @MainActor
    private func eventually(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        _ = try XCTUnwrap(condition() ? true : nil, message)
    }
}
