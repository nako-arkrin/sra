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

    func testTrustDirectionFiltersPeerIDsAndPreservesLegacyEntries() throws {
        let key = String(repeating: "00", count: 32)
        let legacy = Data("\(key)\n".utf8)
        let ids = try CoreTrust.peerIDs(legacy)
        let directions: [(CoreTrust.Direction, CoreTrust.Direction)] = [(.inbound, .outbound), (.outbound, .inbound)]
        for (direction, opposite) in directions {
            let peers = Data("\(direction.rawValue)\(key)\n".utf8)
            XCTAssertEqual(try CoreTrust.peerIDs(legacy, direction: direction), direction == .outbound ? ids : [])
            XCTAssertEqual(try CoreTrust.peerIDs(peers, direction: direction), ids)
            XCTAssertTrue(try CoreTrust.peerIDs(peers, direction: opposite).isEmpty)
        }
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

    func testDirectionalSnapshotCanBeOpenedByLegacyDecoderWithoutGrantingTrust() throws {
        struct LegacyEnvelope: Decodable {
            struct Wrapping: Decodable {
                let enclave: Data
                let publicKey: Data
            }
            let wrapping: Wrapping
            let sealed: Data
        }
        struct LegacyState: Decodable {
            let seed: Data
            let peers: Data
        }

        try XCTSkipUnless(SecureEnclave.isAvailable)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let trust = try CoreTrust(profile: "legacy-decoder-test", root: root)
        let key = String(repeating: "ab", count: 32)
        let peers = Data("out:\(key)\n".utf8)
        try trust.savePeers(peers)
        let bytes = try Data(contentsOf: trust.directory.appendingPathComponent("pairing.sealed"))
        let envelope = try JSONDecoder().decode(LegacyEnvelope.self, from: bytes)
        let privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: envelope.wrapping.enclave)
        let publicKey = try P256.KeyAgreement.PublicKey(x963Representation: envelope.wrapping.publicKey)
        let wrappingKey = try privateKey.sharedSecretFromKeyAgreement(with: publicKey).hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data(), sharedInfo: Data("SRA local trust v1".utf8), outputByteCount: 32)
        let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: envelope.sealed), using: wrappingKey)
        let legacy = try JSONDecoder().decode(LegacyState.self, from: clear)
        XCTAssertEqual(legacy.seed, trust.seed)
        XCTAssertTrue(legacy.peers.isEmpty)
        let reopened = try CoreTrust(profile: "legacy-decoder-test", root: root)
        XCTAssertFalse(reopened.createdIdentity)
        XCTAssertEqual(reopened.peers, peers)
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

    func testLastEndpointIsEncryptedAndOnlyChangesForTheMatchingTrustedDevice() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = "endpoint-storage-test"
        let trust = try CoreTrust(profile: profile, root: root)
        let first = Data((String(repeating: "ab", count: 32) + "\n").utf8)
        let second = Data((String(repeating: "cd", count: 32) + "\n").utf8)
        let firstID = try XCTUnwrap(CoreTrust.peerIDs(first).first)
        let secondID = try XCTUnwrap(CoreTrust.peerIDs(second).first)
        try trust.savePeers(first)
        try trust.saveEndpoint("192.0.2.10:4242", for: secondID, authenticatedPeer: secondID)
        XCTAssertTrue(trust.lastEndpoints.isEmpty)
        try trust.savePeers(first + second)
        try trust.saveEndpoint("192.0.2.10:4242", for: firstID, authenticatedPeer: firstID)
        try trust.saveEndpoint("192.0.2.20:4242", for: firstID, authenticatedPeer: secondID)
        try trust.saveEndpoint("192.0.2.30:4242", for: secondID, authenticatedPeer: secondID)
        XCTAssertEqual(trust.lastEndpoints[firstID], "192.0.2.10:4242")
        try trust.saveEndpoint("[2001:db8::42]:4243", for: firstID, authenticatedPeer: firstID)
        try trust.saveEndpoint(nil, for: firstID, authenticatedPeer: firstID)
        let reopened = try CoreTrust(profile: profile, root: root)
        XCTAssertEqual(reopened.lastEndpoints, [firstID: "[2001:db8::42]:4243", secondID: "192.0.2.30:4242"])
        let bytes = try Data(contentsOf: trust.directory.appendingPathComponent("pairing.sealed"))
        XCTAssertNil(bytes.range(of: Data("[2001:db8::42]:4243".utf8)))
        try reopened.savePeers(second)
        try reopened.saveEndpoint("192.0.2.20:4242", for: firstID, authenticatedPeer: firstID)
        XCTAssertEqual(try CoreTrust(profile: profile, root: root).lastEndpoints, [secondID: "192.0.2.30:4242"])
        try reopened.savePeers(Data("in:".utf8) + second)
        try reopened.saveEndpoint("192.0.2.30:4242", for: secondID, authenticatedPeer: secondID)
        XCTAssertTrue(reopened.lastEndpoints.isEmpty)
        XCTAssertTrue(try CoreTrust(profile: profile, root: root).lastEndpoints.isEmpty)
    }
}
