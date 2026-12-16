import AppKit
import XCTest
@testable import SRA

final class RemoteAppCloseTests: XCTestCase {
    @MainActor
    func testDefaultKeepsRunningAndQuitIsOnlyOfferedForOwnedApps() {
        XCTAssertTrue(RemoteAppClose.shouldAsk(otherWindows: false))
        XCTAssertFalse(RemoteAppClose.shouldAsk(otherWindows: true))
        XCTAssertEqual(RemoteAppClose.choices(canQuit: true), [.keepRunning, .quit])
        XCTAssertEqual(RemoteAppClose.choices(canQuit: false), [.keepRunning])
        let alert = RemoteAppClose.alert(message: "Close", canQuit: true)
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["\r", "", "\u{1b}"])
        XCTAssertEqual(RemoteAppClose.alert(message: "Close", canQuit: false).buttons.count, 2)
    }

    func testNoWindowChoicesRequireOwnership() {
        XCTAssertEqual(RemoteAppClose.noWindowChoices(canQuit: true), [.keepRunning, .quit])
        XCTAssertTrue(RemoteAppClose.noWindowChoices(canQuit: false).isEmpty)
    }

    @MainActor
    func testQuitIdentityRejectsReusedPIDAndDifferentBundleOrPath() {
        let launch = Date(timeIntervalSince1970: 20)
        let path = URL(fileURLWithPath: "/Applications/Editor.app")
        let owned = MacHostBackend.LaunchIdentity(pid: 42, bundle: "sra.editor", path: path, launchedAt: launch)
        XCTAssertTrue(MacHostBackend.matchesQuitTarget(owned, current: owned))
        XCTAssertFalse(MacHostBackend.matchesQuitTarget(owned, current: nil))
        for mismatch in [
            MacHostBackend.LaunchIdentity(pid: 42, bundle: "sra.editor", path: path, launchedAt: launch + 1),
            MacHostBackend.LaunchIdentity(pid: 43, bundle: "sra.editor", path: path, launchedAt: launch),
            MacHostBackend.LaunchIdentity(pid: 42, bundle: "other.editor", path: path, launchedAt: launch),
            MacHostBackend.LaunchIdentity(pid: 42, bundle: "sra.editor", path: path.appendingPathExtension("other"), launchedAt: launch),
        ] {
            XCTAssertFalse(MacHostBackend.matchesQuitTarget(owned, current: mismatch))
        }
    }
}
