import Combine
import CryptoKit
import XCTest
@testable import SRA

final class NetworkConfigurationTests: XCTestCase {
    func testHolePunchRouteIsRecognizedWithoutRememberingItsEndpoint() {
        let route = ConnectionRoute(rawValue: "hole_punch")
        XCTAssertEqual(route, .holePunch)
        XCTAssertEqual(StageDiagnostics.Detail(sanitizing: route?.rawValue), .holePunch)
        XCTAssertFalse(ConnectionRoute.holePunch.remembersEndpoint)
        XCTAssertTrue(ConnectionRoute.direct.remembersEndpoint)
        let endpoint = "192.0.2.20:4242"
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(endpoint, lan: endpoint, via: route, tailscale: endpoint))
    }

    func testOnlyAConnectionToTheEnteredAddressConfirmsIt() {
        let pending = "192.0.2.20:4242"
        XCTAssertEqual(ConnectionRoute.confirmedDirectAddress(pending, lan: nil, via: .direct), pending)
        XCTAssertEqual(ConnectionRoute.confirmedDirectAddress(pending, lan: pending, via: .lan), pending)
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: "192.0.2.20:4243", via: .lan))
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: nil, via: .lan))
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: pending, via: .relay))
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: pending, via: nil))
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: nil, via: .tailscale, tailscale: "100.64.0.1:4242"))
        XCTAssertEqual(ConnectionRoute.confirmedDirectAddress("100.64.0.1:4242", lan: nil, via: .tailscale,
                                                              tailscale: "100.64.0.1:4242"), "100.64.0.1:4242")
    }

    func testNumericEndpointsMatchCoreAddressFormat() {
        XCTAssertEqual(NetworkAddresses.numericEndpoint(" 192.0.2.20:4242\n"), "192.0.2.20:4242")
        XCTAssertEqual(NetworkAddresses.numericEndpoint("[2001:db8::1]:4242"), "[2001:db8::1]:4242")
        for bad in ["example.net:4242", "192.0.2.20", "[2001:db8::1]:0", "2001:db8::1:4242",
                    "192.0.2.20:65536", "192.0.2.20\0hidden:4242", "192.000.002.020:4242"] {
            XCTAssertNil(NetworkAddresses.numericEndpoint(bad), bad)
        }
    }

    func testDirectEndpointsAcceptIPv4IPv6AndDDNSHostnames() {
        XCTAssertEqual(NetworkAddresses.directEndpoint(" 192.0.2.20:4242 "), "192.0.2.20:4242")
        XCTAssertEqual(NetworkAddresses.directEndpoint("[2001:db8::1]:4242"), "[2001:db8::1]:4242")
        XCTAssertEqual(NetworkAddresses.directEndpoint("Home.Example.COM.:4242"), "home.example.com:4242")
        XCTAssertEqual(NetworkAddresses.directEndpoint("my-mac.local:51820"), "my-mac.local:51820")
        for bad in ["home.example.com", "home.example.com:0", "home.example.com:70000",
                    "-bad.example.com:4242", "bad-.example.com:4242", "bad..example.com:4242",
                    "999.999.999.999:4242", "http://example.com:4242", "example.com/a:4242"] {
            XCTAssertNil(NetworkAddresses.directEndpoint(bad), bad)
        }
    }

    func testSTUNResponseParserDecodesXorMappedIPv4() {
        // 203.0.113.42 XOR 0x2112A442 = 0xEA, 0x12, 0xD5, 0x68
        let response: [UInt8] = [
            0x01, 0x01, 0x00, 0x0c,
            0x21, 0x12, 0xa4, 0x42,
            1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,
            0x00, 0x20, 0x00, 0x08,
            0x00, 0x01, 0x31, 0x80,
            203 ^ 0x21, 0 ^ 0x12, 113 ^ 0xa4, 42 ^ 0x42,
        ]
        XCTAssertEqual(PublicAddressProbe.parseSTUNIPv4(response[...]), "203.0.113.42")
        XCTAssertNil(PublicAddressProbe.parseSTUNIPv4([0x01, 0x01][...]))
    }

    func testAddressPayloadDistinguishesLANFromDirectAndSupportsRelayOnly() throws {
        let addresses = NetworkAddresses(lan: "192.168.1.20:4242", direct: ["192.0.2.20:4242"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(addresses.json).utf8)) as? [String: Any])
        XCTAssertEqual(object["lan"] as? String, "192.168.1.20:4242")
        XCTAssertEqual(object["direct"] as? [String], ["192.0.2.20:4242"])
        let relayOnly = NetworkAddresses(lan: nil, direct: [])
        XCTAssertFalse(relayOnly.hasPath(relay: nil))
        XCTAssertTrue(relayOnly.hasPath(relay: RelayConfiguration(address: "192.0.2.10:4242", id: String(repeating: "a", count: 64))))
        let empty = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(relayOnly.json).utf8)) as? [String: Any])
        XCTAssertNil(empty["lan"])
        XCTAssertEqual(empty["direct"] as? [String], [])
    }

    func testRelayRequiresBothValidFields() {
        let hex = String(repeating: "AB", count: 32)
        let saved = RelayConfiguration(address: "192.0.2.10:4242", id: " \(hex)\n")
        XCTAssertEqual(saved?.id, hex.lowercased())
        XCTAssertNil(RelayConfiguration(address: "", id: hex))
        XCTAssertNil(RelayConfiguration(address: "192.0.2.10:4242", id: String(hex.dropLast())))
        XCTAssertNil(RelayConfiguration(address: "192.0.2.10:4242", id: String(repeating: "g", count: 64)))
    }

    func testAutomaticAttemptDoesNotUseSavedDirectAddressOrRelay() throws {
        let relay = try XCTUnwrap(RelayConfiguration(address: "192.0.2.10:4242", id: String(repeating: "a", count: 64)))
        let saved = ["192.0.2.20:4242"]
        let nearby = NetworkAddresses(lan: "192.168.1.20:4242", direct: saved, allowsFallback: false)
        XCTAssertTrue(nearby.hasPath(relay: relay))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(nearby.json).utf8)) as? [String: Any])
        XCTAssertEqual(object["lan"] as? String, "192.168.1.20:4242")
        XCTAssertEqual(object["direct"] as? [String], [])
        XCTAssertNil(object["allowsFallback"])
        XCTAssertEqual(object["no_relay"] as? Bool, true)
        XCTAssertFalse(NetworkAddresses(lan: nil, direct: saved, allowsFallback: false).hasPath(relay: relay))
    }

    func testTailscaleDetectionPrefersIPv4AndIgnoresNonTunnelAddresses() {
        XCTAssertEqual(Tailscale.addresses(in: [
            ("utun0", "fd7a:115c:a1e0::1"), ("en0", "100.64.0.10"),
            ("utun1", "100.127.255.255"), ("utun1", "100.128.0.1"),
            ("utun2", "100.63.255.255"), ("utun2", "fd7a:115c:a1e1::1")
        ]), ["100.127.255.255", "fd7a:115c:a1e0::1"])
    }

    func testAutomaticTailscaleAddressNeedsNeitherLANnorRelay() throws {
        let addresses = NetworkAddresses(lan: nil, direct: ["192.0.2.20:4242"],
                                         tailscale: "100.64.0.1:4242", allowsFallback: false)
        XCTAssertTrue(addresses.hasPath(relay: nil))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(addresses.json).utf8)) as? [String: Any])
        XCTAssertNil(object["lan"])
        XCTAssertEqual(object["direct"] as? [String], [])
        XCTAssertEqual(object["tailscale"] as? String, "100.64.0.1:4242")
        XCTAssertEqual(object["no_relay"] as? Bool, true)
    }

    func testRememberedTailscaleAddressUpdatesOnlyFromTrustedValidMetadata() {
        var addresses = PairedTailscaleAddresses()
        addresses.record("100.64.0.1:4242", for: "host", trusted: false)
        XCTAssertTrue(addresses.endpoints.isEmpty)
        addresses.record("100.64.0.1:4242", for: "host", trusted: true)
        addresses.record("192.0.2.1:4242", for: "host", trusted: true)
        addresses.record(nil, for: "host", trusted: true)
        XCTAssertEqual(addresses.endpoints["host"], "100.64.0.1:4242")
        addresses.record("100.64.0.2:4243", for: "host", trusted: true)
        XCTAssertEqual(addresses.endpoints["host"], "100.64.0.2:4243")
        addresses.record("", for: "host", trusted: true)
        XCTAssertTrue(addresses.endpoints.isEmpty)
    }

    @MainActor
    func testRelayIsOptInAndPersistedOnlyInItsProfile() throws {
        let suite = "SRANetworkConfigurationTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = CoreSession(profile: suite, name: "Test", defaults: defaults)
        let relay = try XCTUnwrap(RelayConfiguration(address: "192.0.2.10:4242", id: String(repeating: "a", count: 64)))
        XCTAssertNil(session.relay)
        XCTAssertTrue(session.applyRelay(relay))
        XCTAssertEqual(CoreSession(profile: suite, name: "Test", defaults: defaults).relay, relay)
        XCTAssertTrue(session.applyRelay(nil))
        XCTAssertNil(CoreSession(profile: suite, name: "Test", defaults: defaults).relay)
    }

    @MainActor
    func testChangingAndRemovingRelayKeepsHostPortAndSavedDirectSession() async throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let hostProfile = "SRARelayHost-\(UUID())"
        let clientProfile = "SRARelayClient-\(UUID())"
        let hostDefaults = try XCTUnwrap(UserDefaults(suiteName: hostProfile))
        let clientDefaults = try XCTUnwrap(UserDefaults(suiteName: clientProfile))
        let fakeInterfaces = [(name: "utun0", address: "100.64.0.42")]
        let hostModel = AppModel(defaults: hostDefaults, profile: hostProfile, name: "Relay Test Host",
                                 localTailscaleIPv4: { Tailscale.addresses(in: fakeInterfaces).first })
        let clientModel = AppModel(defaults: clientDefaults, profile: clientProfile, name: "Relay Test Client",
                                   localTailscaleIPv4: { nil })
        let host = hostModel.core
        let client = clientModel.core
        defer {
            client.start(role: nil, keepTrustWhenInactive: false)
            host.start(role: nil, keepTrustWhenInactive: false)
            for (profile, defaults) in [(hostProfile, hostDefaults), (clientProfile, clientDefaults)] {
                defaults.removePersistentDomain(forName: profile)
                if let directory = try? CoreTrust.storageDirectory(profile: profile) {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
        }

        let first = try XCTUnwrap(RelayConfiguration(address: "127.0.0.1:9", id: String(repeating: "a", count: 64)))
        let second = try XCTUnwrap(RelayConfiguration(address: "127.0.0.1:10", id: String(repeating: "b", count: 64)))
        XCTAssertTrue(host.applyRelay(first))
        host.start(role: .host, keepTrustWhenInactive: false)
        client.start(role: .client, keepTrustWhenInactive: false)
        try await eventually("Host starts: \(host.error ?? "no error")") { host.hostPort != nil }
        let port = try XCTUnwrap(host.hostPort)
        let hostID = try XCTUnwrap(host.deviceID)
        let clientID = try XCTUnwrap(client.deviceID)
        let address = "127.0.0.1:\(port)"

        client.connectManually(to: hostID, directAddress: address)
        try await eventually("Both devices request pairing") { host.prompt != nil && client.prompt != nil }
        XCTAssertEqual(host.prompt?.code, client.prompt?.code)
        XCTAssertNil(client.prompt?.hostToken)
        client.answer(true)
        XCTAssertNotNil(client.prompt, "The client cannot approve pairing")
        client.cancelPairing()
        try await eventually("Cancel clears both prompts") {
            client.connecting == nil && client.prompt == nil && host.prompt == nil
        }
        XCTAssertFalse(client.paired.contains { $0.id == hostID })
        XCTAssertFalse(host.pairedClients.contains { $0.id == clientID })

        client.connectManually(to: hostID, directAddress: address)
        try await eventually("Both devices show a new code") { host.prompt != nil && client.prompt != nil }
        XCTAssertEqual(host.prompt?.code, client.prompt?.code)
        host.answer(true)
        try await eventually("Paired client connects directly") {
            client.connectionRoute == .direct && host.hostPeers.contains { $0.id == clientID } && client.prompt == nil
        }
        XCTAssertEqual(client.directAddresses[hostID], address)
        let tailscale = "100.64.0.42:\(port)"
        try await eventually("Authenticated client learns the fake Tailscale address") {
            client.tailscaleAddresses.endpoints[hostID] == tailscale
        }
        XCTAssertEqual(CoreSession(profile: clientProfile, name: "Reloaded", defaults: clientDefaults)
            .tailscaleAddresses.endpoints[hostID], tailscale)

        var portChanges: [UInt16?] = []
        var connectionChanges: [String?] = []
        let portObservation = host.$hostPort.dropFirst().sink { portChanges.append($0) }
        let clientObservation = client.$connected.dropFirst().sink { connectionChanges.append($0) }
        defer {
            portObservation.cancel()
            clientObservation.cancel()
        }
        for configuration in [second, nil] {
            XCTAssertTrue(host.applyRelay(configuration))
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(host.relay, configuration)
            XCTAssertTrue(host.hosting)
            XCTAssertEqual(host.hostPort, port)
            XCTAssertTrue(host.hostPeers.contains { $0.id == clientID })
            XCTAssertEqual(client.connected, hostID)
            XCTAssertEqual(client.connectionRoute, .direct)
            XCTAssertEqual(client.directAddresses[hostID], address)
            XCTAssertEqual(clientDefaults.dictionary(forKey: "crossNetworkDirectAddresses")?[hostID] as? String, address)
        }
        XCTAssertTrue(portChanges.isEmpty, "The Host must not stop or bind a new port")
        XCTAssertTrue(connectionChanges.isEmpty, "The established direct connection must stay active")
        let routeProfile = "SRATailscaleRoute-\(UUID())"
        let routeDefaults = try XCTUnwrap(UserDefaults(suiteName: routeProfile))
        let routeTrust = try CoreTrust(profile: routeProfile)
        defer {
            routeDefaults.removePersistentDomain(forName: routeProfile)
            try? FileManager.default.removeItem(at: routeTrust.directory)
        }
        try routeTrust.savePeers(CoreTrust(profile: clientProfile).peers)
        routeDefaults.set([hostID: tailscale], forKey: "pairedTailscaleAddresses")
        var localTailscale: String?
        let routeSession = CoreSession(profile: routeProfile, name: "Offline Client", defaults: routeDefaults,
                                       localTailscaleIPv4: { localTailscale })
        defer { routeSession.start(role: nil, keepTrustWhenInactive: false) }
        routeSession.start(role: nil, keepTrustWhenInactive: true)
        XCTAssertTrue(routeSession.paired.contains { $0.id == hostID })
        XCTAssertFalse(routeSession.hasManualRoute(to: hostID))
        localTailscale = "100.64.0.43"
        XCTAssertTrue(routeSession.hasManualRoute(to: hostID))

        client.forget(RemoteDevice(id: hostID, name: "Relay Test Host"))
        XCTAssertNil(client.tailscaleAddresses.endpoints[hostID])
        XCTAssertNil(CoreSession(profile: clientProfile, name: "Reloaded", defaults: clientDefaults)
            .tailscaleAddresses.endpoints[hostID])

        host.start(role: nil, keepTrustWhenInactive: true)
        XCTAssertNil(host.hostPort)
        try await eventually("Stopped host releases its listening socket") { !host.isHostStopping }
        let restartedModel = AppModel(defaults: hostDefaults, profile: hostProfile, name: "Relay Test Host",
                                      localTailscaleIPv4: { Tailscale.addresses(in: fakeInterfaces).first })
        defer { restartedModel.core.start(role: nil, keepTrustWhenInactive: false) }
        restartedModel.core.start(role: .host, keepTrustWhenInactive: false)
        try await eventually("Sharing restarts") { restartedModel.core.hostPort != nil }
        XCTAssertEqual(restartedModel.core.hostPort, port, "Previously paired clients still know this UDP port")
        XCTAssertEqual(restartedModel.core.deviceID, hostID)
        XCTAssertTrue(restartedModel.core.pairedClients.contains { $0.id == clientID })
        restartedModel.core.start(role: nil, keepTrustWhenInactive: true)
        restartedModel.core.start(role: .host, keepTrustWhenInactive: false)
        try await eventually("Immediate resume starts sharing again") { restartedModel.core.hostPort != nil }
        XCTAssertEqual(restartedModel.core.hostPort, port)
    }

    @MainActor
    private func eventually(_ message: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), message)
    }
}
