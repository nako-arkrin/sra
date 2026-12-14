import XCTest
@testable import SRA

final class PersistentCaptureAvailabilityTests: XCTestCase {
    func testEntryRequiresBothFlagAndEntitlement() {
        XCTAssertFalse(PersistentCaptureAvailability.showsEntry(enabled: false) { true })
        XCTAssertFalse(PersistentCaptureAvailability.showsEntry(enabled: true) { false })
        XCTAssertTrue(PersistentCaptureAvailability.showsEntry(enabled: true) { true })
    }
}
