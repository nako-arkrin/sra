import CryptoKit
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

    func testSeedAndPeersPersistEncryptedWithPrivatePermissions() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let trust = try CoreTrust(profile: "local-storage-test", root: root)
        let peers = Data((String(repeating: "ab", count: 32) + "\n").utf8)
        try trust.savePeers(peers)
        let names = try FileManager.default.contentsOfDirectory(atPath: trust.directory.path)
        XCTAssertEqual(names, ["pairing.sealed"])
        let file = trust.directory.appendingPathComponent("pairing.sealed")
        let bytes = try Data(contentsOf: file)
        for value in [trust.seed, peers] {
            XCTAssertNil(bytes.range(of: value))
            XCTAssertNil(bytes.range(of: Data(value.base64EncodedString().utf8)))
        }
        let permissions: (URL) throws -> Int = {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: $0.path)[.posixPermissions] as? Int)
        }
        XCTAssertEqual(try permissions(trust.directory), 0o700)
        XCTAssertEqual(try permissions(file), 0o600)
        let reopened = try CoreTrust(profile: "local-storage-test", root: root)
        XCTAssertFalse(reopened.createdIdentity)
        XCTAssertTrue(reopened.seed == trust.seed)
        XCTAssertTrue(reopened.peers == peers)
    }

    func testMissingAndCorruptStateBothRestartUnpaired() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = "reset-test"
        let previous = try CoreTrust(profile: profile, root: root)
        try previous.savePeers(Data((String(repeating: "ab", count: 32) + "\n").utf8))
        let file = previous.directory.appendingPathComponent("pairing.sealed")
        try Data("corrupt".utf8).write(to: file)
        let replaced = try CoreTrust(profile: profile, root: root)
        XCTAssertTrue(replaced.createdIdentity)
        XCTAssertTrue(replaced.seed != previous.seed)
        XCTAssertTrue(replaced.trustedIDs.isEmpty)
        try FileManager.default.removeItem(at: file)
        let missing = try CoreTrust(profile: profile, root: root)
        XCTAssertTrue(missing.createdIdentity)
        XCTAssertTrue(missing.seed != replaced.seed)
        XCTAssertTrue(missing.trustedIDs.isEmpty)
    }
}
