import XCTest
@testable import SRA

final class HostVirtualDisplayTests: XCTestCase {
    @MainActor
    func testWindowIdentitySurvivesRescanningButDoesNotMatchAnotherInstance() {
        let original = MacHostBackend.windowID(42, instance: 7)
        XCTAssertNotNil(original)
        XCTAssertEqual(MacHostBackend.windowID(42, instance: 7), original)
        XCTAssertNotEqual(MacHostBackend.windowID(42, instance: 8), original)
        XCTAssertNotEqual(MacHostBackend.windowID(43, instance: 7), original)
    }

    @MainActor
    func testDisconnectedOwnersWindowStaysAvailableWithoutMovingIt() {
        let bounds = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let frame = CGRect(x: 50, y: 50, width: 800, height: 600)
        let display = HostVirtualDisplay(enabled: true, makeScreen: { .init(bounds: { bounds }) })

        let launchEpoch = display.placementEpoch
        XCTAssertTrue(display.placeWindow(frame, launchEpoch: launchEpoch, ownerConnected: false, allowed: false) { _ in
            XCTFail("An existing window must not move while its owner is disconnected")
        })
        XCTAssertTrue(display.prepare())
        XCTAssertTrue(display.placeWindow(frame, launchEpoch: launchEpoch, ownerConnected: false, allowed: true) { _ in
            XCTFail("A display created for another peer must not move this window")
        })
        var destination: CGPoint?
        XCTAssertFalse(display.placeWindow(frame, launchEpoch: launchEpoch, ownerConnected: true, allowed: true) { destination = $0 })
        XCTAssertEqual(destination, CGPoint(x: 2480, y: 240))
    }

    @MainActor
    func testEnablingOnlyMovesInstancesLaunchedInTheCurrentOptIn() {
        let bounds = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let frame = CGRect(x: 50, y: 50, width: 800, height: 600)
        let display = HostVirtualDisplay(enabled: false, makeScreen: { .init(bounds: { bounds }) })
        let launchedWhileOff = display.placementEpoch
        display.setEnabled(true)
        XCTAssertTrue(display.prepare())
        let firstOptIn = display.placementEpoch
        XCTAssertTrue(display.placeWindow(frame, launchEpoch: launchedWhileOff, ownerConnected: true, allowed: true) { _ in
            XCTFail("Enabling must not move an already-open window")
        })
        display.stop()
        XCTAssertTrue(display.prepare())
        XCTAssertEqual(display.placementEpoch, firstOptIn)

        display.setEnabled(false)
        display.setEnabled(true)
        XCTAssertTrue(display.prepare())
        XCTAssertTrue(display.placeWindow(frame, launchEpoch: firstOptIn, ownerConnected: true, allowed: true) { _ in
            XCTFail("Re-enabling must not move windows from a previous opt-in")
        })
        var destination: CGPoint?
        XCTAssertFalse(display.placeWindow(frame, launchEpoch: display.placementEpoch,
                                           ownerConnected: true, allowed: true) { destination = $0 })
        XCTAssertEqual(destination, CGPoint(x: 2480, y: 240))
    }

    @MainActor
    func testExistingWindowNeedsActivePeerAuthorizationAndReadyDisplay() {
        let displayBounds = CGRect(x: 1600, y: 0, width: 1600, height: 1000)
        let frame = CGRect(x: 10, y: 60, width: 800, height: 600)
        var ready = false
        let display = HostVirtualDisplay(enabled: true, makeScreen: {
            .init(bounds: { ready ? displayBounds : nil })
        })
        XCTAssertTrue(display.startCreationIfNeeded())
        var moves: [CGPoint] = []
        func place(_ connected: Bool, _ authorized: Bool, _ allowed: Bool = true) {
            _ = display.placeWindow(frame, launchEpoch: nil, ownerConnected: connected,
                                    allowed: allowed, existingAuthorized: authorized) { moves.append($0) }
        }
        place(true, true)
        ready = true
        place(false, true)
        place(true, false)
        place(true, true, false)
        XCTAssertTrue(moves.isEmpty)
        place(true, true)
        XCTAssertEqual(moves, [CGPoint(x: 2000, y: 200)])
        display.setEnabled(false)
        place(true, true)
        XCTAssertEqual(moves.count, 1)
    }

    func testMoveRetrySurvivesMissingAccessibilityWindowAndResetsAfterConfirmation() {
        var state = HostVirtualDisplay.Placement()
        var now = ContinuousClock.now
        for _ in 0..<8 {
            XCTAssertTrue(state.begin(at: now))
            state.attempted(at: now)
            XCTAssertFalse(state.begin(at: now.advanced(by: .milliseconds(50))))
            now = now.advanced(by: .seconds(5))
        }
        XCTAssertEqual(state.attempts, 8)
        state.confirmed(at: now)
        XCTAssertEqual(state.attempts, 0)
        XCTAssertFalse(state.begin(at: now))
        XCTAssertTrue(state.begin(at: now.advanced(by: .seconds(1))))
    }

    @MainActor
    func testOptInReusesScreenAndReleasesItWhenDisabledOrStopped() {
        final class Token {}
        weak var active: Token?
        let bounds = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        var creations = 0
        let display = HostVirtualDisplay(enabled: false, makeScreen: {
            creations += 1
            let token = Token()
            active = token
            return .init(bounds: { withExtendedLifetime(token) { bounds } })
        })

        XCTAssertTrue(display.prepare())
        XCTAssertEqual(creations, 0)
        display.setEnabled(true)
        XCTAssertTrue(display.prepare())
        XCTAssertTrue(display.prepare())
        XCTAssertEqual(creations, 1)
        XCTAssertEqual(display.bounds, bounds)
        XCTAssertNotNil(active)

        display.stop()
        XCTAssertNil(active)
        XCTAssertNil(display.bounds)
        XCTAssertTrue(display.prepare())
        XCTAssertEqual(creations, 2)

        display.setEnabled(false)
        XCTAssertNil(active)
        XCTAssertNil(display.bounds)
        XCTAssertTrue(display.prepare())
        XCTAssertEqual(creations, 2)
    }

    @MainActor
    func testFailedOrLostScreenIsNotUsed() {
        var available = false
        let display = HostVirtualDisplay(enabled: true, makeScreen: {
            guard available else { return nil }
            return .init(bounds: { available ? CGRect(x: 0, y: 0, width: 1920, height: 1080) : nil })
        })
        XCTAssertFalse(display.prepare())
        available = true
        XCTAssertTrue(display.prepare())
        available = false
        XCTAssertFalse(display.prepare())
        XCTAssertNil(display.bounds)
    }

    @MainActor
    func testDisplayOriginExtendsTheRightmostScreenAndCanBeUnsetForHeadlessHosts() {
        XCTAssertNil(HostVirtualDisplay.extendedOrigin(existing: []))
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let secondary = CGRect(x: 1920, y: -200, width: 1024, height: 768)
        XCTAssertEqual(HostVirtualDisplay.extendedOrigin(existing: [main, secondary]), CGPoint(x: 2944, y: -200))
    }

    @MainActor
    func testPlacementKeepsWindowSizeAndDoesNotMoveWindowsAlreadyOnTheDisplay() {
        let display = CGRect(x: 1920, y: -200, width: 1920, height: 1080)
        let window = CGRect(x: 100, y: 100, width: 800, height: 600)
        XCTAssertEqual(HostVirtualDisplay.destination(for: window, on: display), CGPoint(x: 2480, y: 40))
        XCTAssertNil(HostVirtualDisplay.destination(for: CGRect(x: 2480, y: 40, width: 800, height: 600), on: display))
        let oversized = CGRect(x: 0, y: 0, width: 2500, height: 1500)
        XCTAssertEqual(HostVirtualDisplay.destination(for: oversized, on: display), CGPoint(x: 1944, y: -168))
        let overflowing = CGRect(x: 2000, y: 600, width: 800, height: 600)
        XCTAssertEqual(HostVirtualDisplay.destination(for: overflowing, on: display), CGPoint(x: 2000, y: 280))
        // Maximized window sitting right below menu bar should not trigger an infinite pull-back loop.
        let maximizedBelowMenuBar = CGRect(x: 1920, y: -162, width: 1920, height: 1050)
        XCTAssertNil(HostVirtualDisplay.destination(for: maximizedBelowMenuBar, on: display))
    }

    @MainActor
    func testClientDisplayModeClampsAndPreservesAspectRatio() {
        XCTAssertEqual(
            HostVirtualDisplay.DisplayMode.clamped(width: 1728, height: 1117, scale: 2),
            HostVirtualDisplay.DisplayMode(width: 1728, height: 1116, hiDPI: true)
        )
        XCTAssertEqual(
            HostVirtualDisplay.DisplayMode.clamped(width: 2560, height: 1440, scale: 2),
            HostVirtualDisplay.DisplayMode(width: 2048, height: 1152, hiDPI: true)
        )
        XCTAssertEqual(
            HostVirtualDisplay.DisplayMode.clamped(width: 2560, height: 1440, scale: 1),
            HostVirtualDisplay.DisplayMode(width: 2560, height: 1440, hiDPI: false)
        )
    }
}
