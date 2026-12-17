import AppKit
import XCTest
@testable import SRA

final class DockAppStackTests: XCTestCase {
    func testPanelHeightFitsRowsAndCapsTheScrollingGrid() {
        let available = CGSize(width: 1000, height: 700)
        XCTAssertEqual(DockStackLayout.columns(width: 556), 6)
        XCTAssertEqual(DockStackLayout(appCount: 0).size(available: available).height, 118)
        XCTAssertEqual(DockStackLayout(appCount: 6).size(available: available).height, 162)
        XCTAssertEqual(DockStackLayout(appCount: 7).size(available: available).height, 256)
        XCTAssertEqual(DockStackLayout(appCount: 24).size(available: available).height, 444)
        XCTAssertEqual(DockStackLayout(appCount: 25).size(available: available).height, 444)
        XCTAssertEqual(DockStackLayout(appCount: 6, browseOnly: true).size(available: available).height, 190)
        XCTAssertEqual(DockStackLayout(appCount: 6, hasBottomArrow: true).size(available: available).height, 170)
        let small = CGSize(width: 280, height: 180)
        XCTAssertEqual(DockStackLayout.columns(width: small.width), 2)
        XCTAssertEqual(DockStackLayout(appCount: 4).size(available: small), small)
    }

    func testSelectingAPairedHostShowsItsCatalogWithoutGivingItAppControls() {
        let current = RemoteDevice(id: "current", name: "Desk")
        let other = RemoteDevice(id: "other", name: "Studio")
        let discovered = RemoteDevice(id: other.id, name: "Studio Mac")
        let unpaired = RemoteDevice(id: "unknown", name: "Nearby Mac")
        let currentApp = RemoteApp(id: "editor", name: "Notes", icon: nil, device: current)
        let otherApp = RemoteApp(id: "editor", name: "TextEdit", icon: nil, device: other)
        var library = RemoteAppLibrary()
        library.replace([currentApp], for: current.id)
        library.replace([otherApp], for: other.id)
        library.markUnavailable(other.id)
        library.replace([RemoteApp(id: "editor", name: "Hidden", icon: nil, device: unpaired)], for: unpaired.id)

        func catalog(_ selection: String?, disconnecting: Bool = false) -> DockHostCatalog {
            DockHostCatalog(selection: selection, paired: [other, current], discovered: [discovered, unpaired],
                            current: current, activeApps: [currentApp], disconnecting: disconnecting, library: library)
        }

        let active = catalog(nil)
        XCTAssertEqual(active.hosts, [current, discovered])
        XCTAssertEqual(active.host, current)
        XCTAssertEqual(active.apps, [currentApp])
        XCTAssertTrue(active.canUseApps)

        let browsing = catalog(other.id)
        XCTAssertEqual(browsing.host, discovered)
        XCTAssertEqual(browsing.apps, [otherApp])
        XCTAssertFalse(browsing.canUseApps)
        XCTAssertTrue(browsing.layout.browseOnly)
        XCTAssertEqual(catalog(unpaired.id).host, current)
        XCTAssertFalse(catalog(current.id, disconnecting: true).canUseApps)
    }

    func testMissingIconUsesLocalizedMonogramAndStableTint() {
        XCTAssertEqual(DockAppPlaceholder.monogram(name: "  éditeur  "), "É")
        XCTAssertEqual(DockAppPlaceholder.monogram(name: "备忘录"), "备")
        XCTAssertEqual(DockAppPlaceholder.monogram(name: "  "), "?")
        XCTAssertNotEqual(DockAppPlaceholder.tintIndex(id: "notes"), DockAppPlaceholder.tintIndex(id: "numbers"))
    }

    func testQuitTargetOnlyUsesOwnedInstancesOfTheSelectedApp() {
        var instances = DockAppInstances()
        XCTAssertNil(instances.quitTarget(for: "editor"))
        instances.recordOwned(1, app: "editor")
        instances.recordOwned(2, app: "editor")
        instances.recordOwned(3, app: "notes")
        XCTAssertEqual(instances.quitTarget(for: "editor"), 2)
        instances.remove(2)
        XCTAssertEqual(instances.quitTarget(for: "editor"), 1)
        instances.remove(1)
        XCTAssertNil(instances.quitTarget(for: "editor"))
        XCTAssertEqual(instances.quitTarget(for: "notes"), 3)
    }

    func testReconnectRequiresFreshHostOwnershipForQuit() {
        var instances = DockAppInstances()
        instances.record(10, app: "editor", canQuit: true)
        instances.record(20, app: "notes", canQuit: true)
        instances.invalidate()
        XCTAssertNil(instances.quitTarget(for: "editor"))
        XCTAssertFalse(instances.canQuit(20))

        instances.record(.init(window: .init(value: 1), app: .init(value: "editor"), title: "",
                               bounds: nil, instance: .init(value: 10), canQuit: true))
        XCTAssertEqual(instances.quitTarget(for: "editor"), 10)
        XCTAssertNil(instances.quitTarget(for: "notes"))
        instances.record(.init(window: .init(value: 1), app: .init(value: "editor"), title: "",
                               bounds: nil, instance: .init(value: 10), canQuit: false))
        XCTAssertFalse(instances.canQuit(10))
    }

    func testPlacementAnchorsToBottomDockAndClampsAtEdge() {
        let screen = CGRect(x: 1000, y: 0, width: 800, height: 700)
        let visible = CGRect(x: 1000, y: 64, width: 800, height: 608)
        XCTAssertEqual(DockStackPlacement.origin(size: CGSize(width: 300, height: 350),
            pointer: CGPoint(x: 1740, y: 30), screen: screen, visible: visible, orientation: nil),
            CGPoint(x: 1500, y: 72))
    }

    func testPlacementSupportsSideAndHiddenDock() {
        let screen = CGRect(x: 0, y: 0, width: 800, height: 700)
        let size = CGSize(width: 300, height: 350)
        let left = CGRect(x: 64, y: 0, width: 736, height: 672)
        XCTAssertEqual(DockStackPlacement.origin(size: size, pointer: CGPoint(x: 32, y: 400),
            screen: screen, visible: left, orientation: nil), CGPoint(x: 72, y: 225))
        let hidden = CGRect(x: 0, y: 3, width: 800, height: 669)
        XCTAssertEqual(DockStackPlacement.origin(size: size, pointer: CGPoint(x: 790, y: 400),
            screen: screen, visible: hidden, orientation: "right"), CGPoint(x: 492, y: 225))
    }

    func testRestoringForQuitLeavesOtherInstancesDetached() {
        var detached = DetachedProxyWindows()
        detached.insert(.init(window: .init(value: 1), app: .init(value: "editor"),
                              title: "", bounds: nil, instance: .init(value: 10)))
        detached.insert(.init(window: .init(value: 2), app: .init(value: "editor"),
                              title: "", bounds: nil, instance: .init(value: 20)))
        XCTAssertEqual(detached.take(appID: "editor", instance: 20).map(\.id), [2])
        XCTAssertEqual(detached.take(appID: "editor").map(\.id), [1])
    }

    @MainActor
    func testErrorReopensLauncherOnlyWhenItCannotAlreadyShowItsAlert() async {
        let core = CoreSession(profile: "dock-error-test", name: "Test", defaults: .standard)
        var launcherVisible = true
        let reopened = expectation(description: "reopen the launcher to present the error")
        let stack = DockAppStack(core: core, isLauncherVisible: { launcherVisible }) {
            XCTAssertFalse(launcherVisible)
            XCTAssertEqual(core.error, "Hidden launcher error")
            reopened.fulfill()
        }
        core.error = "Visible launcher error"
        let dispatched = expectation(description: "deliver the visible launcher error")
        DispatchQueue.main.async { dispatched.fulfill() }
        await fulfillment(of: [dispatched], timeout: 1)
        launcherVisible = false
        core.error = "Hidden launcher error"
        await fulfillment(of: [reopened], timeout: 1)
        withExtendedLifetime(stack) {}
    }
}
