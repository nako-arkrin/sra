import CryptoKit
import Foundation
import Security

enum CoreError: LocalizedError {
    case failed, keychain(OSStatus), invalidTrust

    var errorDescription: String? {
        switch self {
        case .failed: String(localized: "The shared connection service could not complete this request.")
        case .keychain(let code): SecCopyErrorMessageString(code, nil) as String? ?? "Keychain (\(code))"
        case .invalidTrust: String(localized: "This Mac’s stored pairing information is invalid.")
        }
    }
}

struct CoreTrust {
    let directory: URL
    let allowlist: URL
    private let service: String
    private(set) var trustedIDs = Set<String>()
    private var snapshot = Data()

    init(profile: String) throws {
        service = "io.github.nako-arkrin.sra.core.\(profile)"
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        allowlist = directory.appendingPathComponent("peers")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            if let stored = try read("peers") {
                trustedIDs = try Self.peerIDs(stored)
                snapshot = stored
                try stored.write(to: allowlist, options: .atomic)
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func seed() throws -> Data {
        if let seed = try read("seed") {
            guard seed.count == 32 else { throw CoreError.invalidTrust }
            return seed
        }
        var seed = Data(count: 32)
        let status = seed.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw CoreError.keychain(status) }
        try write(seed, account: "seed")
        return seed
    }

    mutating func update() throws -> Bool {
        guard FileManager.default.fileExists(atPath: allowlist.path) else { return false }
        let new = try Data(contentsOf: allowlist)
        guard new != snapshot else { return false }
        let ids = try Self.peerIDs(new)
        try write(new, account: "peers")
        snapshot = new
        trustedIDs = ids
        return true
    }

    static func peerIDs(_ data: Data) throws -> Set<String> {
        guard let text = String(data: data, encoding: .utf8) else { throw CoreError.invalidTrust }
        return try Set(text.split(separator: "\n").map { line in
            let bytes = Array(line.utf8)
            guard bytes.count == 64 else { throw CoreError.invalidTrust }
            let key = try Data(stride(from: 0, to: bytes.count, by: 2).map {
                guard let value = UInt8(String(decoding: bytes[$0..<$0 + 2], as: UTF8.self), radix: 16)
                else { throw CoreError.invalidTrust }
                return value
            })
            return SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        })
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private func read(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &value)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = value as? Data else { throw CoreError.keychain(result) }
        return data
    }

    private func write(_ data: Data, account: String) throws {
        var query = query(account)
        let update = [kSecValueData as String: data]
        let result = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if result == errSecSuccess { return }
        guard result == errSecItemNotFound else { throw CoreError.keychain(result) }
        query[kSecValueData as String] = data
        let added = SecItemAdd(query as CFDictionary, nil)
        guard added == errSecSuccess else { throw CoreError.keychain(added) }
    }
}
