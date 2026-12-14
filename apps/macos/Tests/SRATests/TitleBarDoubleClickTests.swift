import XCTest
@testable import SRA

final class TitleBarDoubleClickTests: XCTestCase {
    func testModernPreferenceOverridesLegacyPreference() {
        XCTAssertEqual(TitleBarDoubleClick.action(preference: "Maximize", legacyMinimize: true), .zoom)
        XCTAssertEqual(TitleBarDoubleClick.action(preference: "Fill", legacyMinimize: true), .fill)
        XCTAssertEqual(TitleBarDoubleClick.action(preference: "Minimize", legacyMinimize: false), .minimize)
        XCTAssertEqual(TitleBarDoubleClick.action(preference: "None", legacyMinimize: true), .none)
    }

    func testFallsBackToLegacyMinimizeAndDefaultsToZoom() {
        XCTAssertEqual(TitleBarDoubleClick.action(preference: nil, legacyMinimize: true), .minimize)
        XCTAssertEqual(TitleBarDoubleClick.action(preference: nil, legacyMinimize: false), .zoom)
    }
}
