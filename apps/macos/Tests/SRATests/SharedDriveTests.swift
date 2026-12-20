import Foundation
import XCTest
@testable import SRA

final class SharedDriveTests: XCTestCase {
    func testLocalMountEndpointRejectsForeignAddressesAndExtraComponents() {
        let token = String(repeating: "a", count: 32)
        let base = "http://127.0.0.1:32001/\(token)/"
        XCTAssertTrue(SharedDriveMount.validEndpoint(base))
        for bad in [base + "file", base + "?key=value", "http://localhost:32001/\(token)/",
                    "http://127.0.0.1:0/\(token)/", "http://127.0.0.1:32001@remote/\(token)/",
                    "http://127.0.0.1:32001/", "file:///Volumes/"] {
            XCTAssertFalse(SharedDriveMount.validEndpoint(bad))
        }
    }

    func testFolderDefaultsToReadOnlyAndExcludesPrivateRoots() throws {
        let home = URL(fileURLWithPath: "/Users/sra-fixture")
        let folder = try XCTUnwrap(SharedFolder(home.appendingPathComponent("Documents"), home: home))
        XCTAssertFalse(folder.writable)
        XCTAssertEqual(folder.name, "Documents")
        for root in [home.path, "/", "/System", "/Users/sra-fixture2/Folder", "/Volumes/Disk",
                     home.path + "/Library", home.path + "/.ssh", home.path + "/Library/Preferences"] {
            XCTAssertNil(SharedFolder(URL(fileURLWithPath: root), home: home))
        }
    }
}
