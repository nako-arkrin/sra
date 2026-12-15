import XCTest
@testable import SRA

final class AutomaticHostSelectionTests: XCTestCase {
    func testSlowTailscaleFailuresGiveOtherRememberedHostsATurn() {
        let hosts = ["A", "B", "C"].map { RemoteDevice(id: $0, name: $0) }
        let trusted = Set(hosts.map(\.id))
        let now = ContinuousClock.now
        let firstTimeout = now.advanced(by: .seconds(60))
        let secondTimeout = firstTimeout.advanced(by: .seconds(60))
        var selection = AutomaticHostSelection(manualHosts: [])
        XCTAssertEqual(selection.nextHost(in: [], trusted: trusted, remembered: hosts, now: now), hosts[0])
        selection.triedTailscale(hosts[0].id, now: firstTimeout)
        XCTAssertEqual(selection.nextHost(in: [], trusted: trusted, remembered: hosts, now: firstTimeout), hosts[1])
        selection.triedTailscale(hosts[1].id, now: secondTimeout)
        XCTAssertEqual(selection.nextHost(in: [], trusted: trusted, remembered: hosts, now: secondTimeout), hosts[2])
    }

    func testRememberedTailscaleHostCanReconnectWithoutDiscoveryButNotAfterRevocation() {
        let remote = RemoteDevice(id: "remote", name: "Remote")
        let nearby = RemoteDevice(id: "nearby", name: "Nearby")
        let now = ContinuousClock.now
        let trusted = Set([remote.id, nearby.id])
        var selection = AutomaticHostSelection(manualHosts: [])
        XCTAssertEqual(selection.nextHost(in: [], trusted: trusted, remembered: [remote]), remote)
        XCTAssertEqual(selection.nextHost(in: [nearby], trusted: trusted, remembered: [remote]), nearby)
        XCTAssertEqual(selection.nextHost(in: [nearby], trusted: trusted, remembered: [remote],
                                          preferred: remote.id), remote)
        selection.triedTailscale(remote.id, now: now)
        XCTAssertNil(selection.nextHost(in: [], trusted: trusted, remembered: [remote], now: now))
        XCTAssertEqual(selection.nextHost(in: [], trusted: trusted, remembered: [remote],
                                          now: now.advanced(by: .seconds(15))), remote)
        XCTAssertNil(selection.nextHost(in: [], trusted: [], remembered: [remote]))
        selection.forget(remote.id)
        XCTAssertNil(selection.nextHost(in: [], trusted: trusted, remembered: [remote]))
    }
    func testManualDisconnectOnlyPausesCatalogForThatMac() {
        let disconnected = RemoteDevice(id: "first", name: "First Mac")
        let other = RemoteDevice(id: "second", name: "Second Mac")
        var selection = AutomaticHostSelection(manualHosts: [])
        selection.enabled = false

        XCTAssertNil(selection.nextHost(in: [other], trusted: [other.id]))
        XCTAssertFalse(selection.allowsCatalog(for: disconnected.id, disconnectedHost: disconnected.id))
        XCTAssertTrue(selection.allowsCatalog(for: other.id, disconnectedHost: disconnected.id))

        selection.forget(other.id)
        XCTAssertFalse(selection.allowsCatalog(for: other.id, disconnectedHost: disconnected.id))
        selection.enabled = true
        XCTAssertTrue(selection.allowsCatalog(for: disconnected.id, disconnectedHost: disconnected.id))
    }

    func testForgettingOneHostLeavesOtherTrustedHostsEligible() {
        let forgotten = RemoteDevice(id: "forgotten", name: "Forgotten")
        let other = RemoteDevice(id: "other", name: "Other")
        var selection = AutomaticHostSelection(manualHosts: [])
        selection.forget(forgotten.id)
        XCTAssertEqual(selection.nextHost(in: [forgotten, other], trusted: [forgotten.id, other.id]), other)
    }

    func testOnlyTrustedHostsThatDoNotRequirePairingAreEligible() {
        let unknown = RemoteDevice(id: "unknown", name: "Unknown")
        let needsPairing = RemoteDevice(id: "stale", name: "Previously Paired")
        let paired = RemoteDevice(id: "paired", name: "Paired")
        var selection = AutomaticHostSelection(manualHosts: [needsPairing.id])
        let trusted: Set<String> = [needsPairing.id, paired.id]

        XCTAssertNil(selection.nextHost(in: [unknown, needsPairing], trusted: trusted))
        XCTAssertEqual(selection.nextHost(in: [unknown, needsPairing, paired], trusted: trusted), paired)
        selection.enabled = false
        XCTAssertNil(selection.nextHost(in: [paired], trusted: trusted))
    }
}
