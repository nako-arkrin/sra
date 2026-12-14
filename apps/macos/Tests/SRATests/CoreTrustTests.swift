import XCTest
@testable import SRA

final class CoreTrustTests: XCTestCase {
    func testPeerIDUsesTheCorePublicKeyHash() throws {
        let key = String(repeating: "00", count: 32)
        XCTAssertEqual(try CoreTrust.peerIDs(Data("\(key)\n".utf8)), [
            "66687aadf862bd776c8fc18b8e9f8e20089714856ee233b3902a591d0d5f2925"
        ])
        XCTAssertTrue(try CoreTrust.peerIDs(Data()).isEmpty)
        XCTAssertThrowsError(try CoreTrust.peerIDs(Data("not a public key".utf8)))
    }
}
