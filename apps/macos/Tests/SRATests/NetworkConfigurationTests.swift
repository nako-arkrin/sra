import XCTest
@testable import SRA

final class NetworkConfigurationTests: XCTestCase {
    func testOnlyAConnectionToTheEnteredAddressConfirmsIt() {
        let pending = "192.0.2.20:4242"
        XCTAssertEqual(ConnectionRoute.confirmedDirectAddress(pending, lan: nil, via: .direct), pending)
        XCTAssertEqual(ConnectionRoute.confirmedDirectAddress(pending, lan: pending, via: .lan), pending)
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: "192.0.2.20:4243", via: .lan))
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: nil, via: .lan))
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: pending, via: .relay))
        XCTAssertNil(ConnectionRoute.confirmedDirectAddress(pending, lan: pending, via: nil))
    }

    func testNumericEndpointsMatchCoreAddressFormat() {
        XCTAssertEqual(NetworkAddresses.numericEndpoint(" 192.0.2.20:4242\n"), "192.0.2.20:4242")
        XCTAssertEqual(NetworkAddresses.numericEndpoint("[2001:db8::1]:4242"), "[2001:db8::1]:4242")
        for bad in ["example.net:4242", "192.0.2.20", "[2001:db8::1]:0", "2001:db8::1:4242",
                    "192.0.2.20:65536", "192.0.2.20\0hidden:4242", "192.000.002.020:4242"] {
            XCTAssertNil(NetworkAddresses.numericEndpoint(bad), bad)
        }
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
        XCTAssertFalse(NetworkAddresses(lan: nil, direct: saved, allowsFallback: false).hasPath(relay: relay))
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
}
