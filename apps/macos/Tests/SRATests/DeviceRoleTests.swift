import XCTest
@testable import SRA

final class DeviceRoleTests: XCTestCase {
    func testStoppingSharingDoesNotEnableHostOrDisableClientRole() {
        XCTAssertNil(DeviceRole.host.serviceRole(setupComplete: true, sharingPaused: true))
        XCTAssertEqual(DeviceRole.both.serviceRole(setupComplete: true, sharingPaused: true), .client)
        XCTAssertEqual(DeviceRole.both.serviceRole(setupComplete: true, sharingPaused: false), .both)
        XCTAssertEqual(DeviceRole.client.serviceRole(setupComplete: true, sharingPaused: true), .client)
        XCTAssertNil(DeviceRole.host.serviceRole(setupComplete: false, sharingPaused: false))
    }
}
