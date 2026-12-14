import XCTest
@testable import SRA

final class AutomaticHostSelectionTests: XCTestCase {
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
