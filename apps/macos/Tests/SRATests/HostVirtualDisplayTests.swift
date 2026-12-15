import XCTest
@testable import SRA

final class HostVirtualDisplayTests: XCTestCase {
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
    }
}
