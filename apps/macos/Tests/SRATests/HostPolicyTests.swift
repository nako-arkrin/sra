import XCTest
@testable import SRA

final class HostPolicyTests: XCTestCase {
    func testPrivateDefaults() {
        let policy = HostPolicy()
        XCTAssertFalse(policy.shares("app"))
        XCTAssertFalse(policy.allowsOpenWindow(appID: "app", authenticatedPeerID: "peer"))
    }

    func testOpenWindowsRequireBothSharedAppAndEnabledPeer() {
        var policy = HostPolicy(mode: .selected, selected: ["shared"], openWindowPeers: ["allowed"])
        XCTAssertTrue(policy.allowsOpenWindow(appID: "shared", authenticatedPeerID: "allowed"))
        XCTAssertFalse(policy.allowsOpenWindow(appID: "private", authenticatedPeerID: "allowed"))
        XCTAssertFalse(policy.allowsOpenWindow(appID: "shared", authenticatedPeerID: "other"))

        policy.mode = .all
        XCTAssertTrue(policy.allowsOpenWindow(appID: "private", authenticatedPeerID: "allowed"))
        XCTAssertFalse(policy.allowsOpenWindow(appID: "private", authenticatedPeerID: "other"))
    }
}
