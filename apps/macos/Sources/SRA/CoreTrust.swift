import CryptoKit
import Darwin
import Foundation
import Security

enum CoreError: LocalizedError {
    case failed, secureStorageUnavailable, invalidTrust

    var errorDescription: String? {
        switch self {
        case .failed: String(localized: "The shared connection service could not complete this request.")
        case .secureStorageUnavailable: String(localized: "This Mac cannot open Secure Enclave pairing storage.")
        case .invalidTrust: String(localized: "This Mac’s stored pairing information is invalid.")
        }
    }
}

final class CoreTrust: @unchecked Sendable {
    let directory: URL
    let seed: Data
    let createdIdentity: Bool
    private let file: URL
    private let wrapping: Wrapping
    private let key: SymmetricKey
    private let lock = NSLock()
    private var snapshot: Data
    private var endpoints: [String: String]
    private var active = true

    private struct PairingState: Codable {
        let seed: Data
        let peers: Data
        let directionalPeers: Data?
        let endpoints: [String: String]?

        var snapshot: Data { directionalPeers ?? peers }
    }

    private struct Wrapping: Codable {
        let enclave: Data
        let publicKey: Data

        func deriveKey() throws -> SymmetricKey {
            let publicKey = try P256.KeyAgreement.PublicKey(x963Representation: publicKey)
            let privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: enclave)
            return try Self.deriveKey(privateKey, publicKey: publicKey)
        }

        static func make() throws -> (Self, SymmetricKey) {
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                               .privateKeyUsage, nil) else {
                throw CoreError.secureStorageUnavailable
            }
            let privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
            let publicKey = P256.KeyAgreement.PrivateKey().publicKey
            return (.init(enclave: privateKey.dataRepresentation, publicKey: publicKey.x963Representation),
                    try deriveKey(privateKey, publicKey: publicKey))
        }

        private static func deriveKey(_ privateKey: SecureEnclave.P256.KeyAgreement.PrivateKey,
                                      publicKey: P256.KeyAgreement.PublicKey) throws -> SymmetricKey {
            try privateKey.sharedSecretFromKeyAgreement(with: publicKey).hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: Data(), sharedInfo: Data("SRA local trust v1".utf8), outputByteCount: 32)
        }
    }

    private struct Envelope: Codable {
        let wrapping: Wrapping
        let sealed: Data
    }

    static func storageDirectory(profile: String, root: URL? = nil) throws -> URL {
        let support = try root ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true)
        let profileHash = SHA256.hash(data: Data(profile.utf8)).map { String(format: "%02x", $0) }.joined()
        return support.appendingPathComponent("SRA/LocalPairing/v1", isDirectory: true)
            .appendingPathComponent(profileHash, isDirectory: true)
    }

    init(profile: String, root: URL? = nil) throws {
        guard SecureEnclave.isAvailable else { throw CoreError.secureStorageUnavailable }
        directory = try Self.storageDirectory(profile: profile, root: root)
        file = directory.appendingPathComponent("pairing.sealed")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if let (envelope, key, state) = try Self.load(file) {
            self.key = key
            wrapping = envelope.wrapping
            seed = state.seed
            snapshot = state.snapshot
            let trusted = try Self.peerIDs(state.snapshot, direction: .outbound)
            endpoints = (state.endpoints ?? [:]).filter { trusted.contains($0.key) }
                .compactMapValues(NetworkAddresses.numericEndpoint)
            createdIdentity = false
        } else {
            (wrapping, key) = try Wrapping.make()
            seed = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            snapshot = Data()
            endpoints = [:]
            createdIdentity = true
            try persist(peers: snapshot, endpoints: endpoints)
        }
    }

    private static func load(_ file: URL) throws -> (Envelope, SymmetricKey, PairingState)? {
        let bytes: Data
        do {
            bytes = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes),
              (try? P256.KeyAgreement.PublicKey(x963Representation: envelope.wrapping.publicKey)) != nil,
              let cipher = try? AES.GCM.SealedBox(combined: envelope.sealed) else { return nil }
        let key: SymmetricKey
        do {
            key = try envelope.wrapping.deriveKey()
        } catch {
            throw CoreError.secureStorageUnavailable
        }
        guard let clear = try? AES.GCM.open(cipher, using: key),
              let state = try? JSONDecoder().decode(PairingState.self, from: clear),
              state.seed.count == 32, (try? peerIDs(state.snapshot)) != nil else { return nil }
        return (envelope, key, state)
    }

    var peers: Data { lock.withLock { snapshot } }
    var trustedIDs: Set<String> { (try? Self.peerIDs(peers)) ?? [] }
    var lastEndpoints: [String: String] { lock.withLock { endpoints } }

    enum Direction: String { case inbound = "in:", outbound = "out:" }

    func trustedIDs(for direction: Direction) -> Set<String> {
        (try? Self.peerIDs(peers, direction: direction)) ?? []
    }

    func stopSaving() {
        lock.withLock { active = false }
    }

    func savePeers(_ peers: Data) throws {
        try lock.withLock {
            guard active else { throw CoreError.failed }
            guard snapshot != peers else { return }
            let trusted = try Self.peerIDs(peers, direction: .outbound)
            let retained = endpoints.filter { trusted.contains($0.key) }
            try persist(peers: peers, endpoints: retained)
            endpoints = retained
            snapshot = peers
        }
    }

    func saveEndpoint(_ address: String?, for peer: String, authenticatedPeer: String) throws {
        guard authenticatedPeer == peer, let address = address.flatMap(NetworkAddresses.numericEndpoint) else { return }
        try lock.withLock {
            guard active else { throw CoreError.failed }
            guard (try Self.peerIDs(snapshot, direction: .outbound)).contains(peer),
                  endpoints[peer] != address else { return }
            var updated = endpoints
            updated[peer] = address
            try persist(peers: snapshot, endpoints: updated)
            endpoints = updated
        }
    }

    private func persist(peers: Data, endpoints: [String: String]) throws {
        try Self.save(.init(seed: seed, peers: Data(), directionalPeers: peers,
                            endpoints: endpoints.isEmpty ? nil : endpoints),
                      wrapping: wrapping, key: key, to: file)
    }

    private static func save(_ state: PairingState, wrapping: Wrapping, key: SymmetricKey, to file: URL) throws {
        let plaintext = try JSONEncoder().encode(state)
        guard let sealed = try AES.GCM.seal(plaintext, using: key).combined else { throw CoreError.failed }
        let ciphertext = try JSONEncoder().encode(Envelope(wrapping: wrapping, sealed: sealed))
        var template = Array(file.deletingLastPathComponent().appendingPathComponent(".pairing.XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = unlink(template) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: ciphertext)
        try handle.synchronize()
        try handle.close()
        guard rename(template, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func peerIDs(_ data: Data, direction: Direction? = nil) throws -> Set<String> {
        guard let text = String(data: data, encoding: .utf8) else { throw CoreError.invalidTrust }
        return try Set(text.split(separator: "\n").compactMap { line in
            let marker = [Direction.inbound, .outbound].first { line.hasPrefix($0.rawValue) }
            let bytes = Array(line.dropFirst(marker?.rawValue.count ?? 0).utf8)
            guard bytes.count == 64 else { throw CoreError.invalidTrust }
            let key = try Data(stride(from: 0, to: bytes.count, by: 2).map {
                guard let value = UInt8(String(decoding: bytes[$0..<$0 + 2], as: UTF8.self), radix: 16)
                else { throw CoreError.invalidTrust }
                return value
            })
            if let direction, direction != (marker ?? .outbound) { return nil }
            return SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        })
    }

}
