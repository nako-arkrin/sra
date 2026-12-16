import Darwin
import Foundation

enum ConnectionRoute: String {
    case lan, direct, tailscale, relay
    case holePunch = "hole_punch"

    var remembersEndpoint: Bool {
        switch self {
        case .lan, .direct, .tailscale: true
        case .holePunch, .relay: false
        }
    }

    static func confirmedDirectAddress(_ pending: String, lan: String?, via route: Self?, tailscale: String? = nil) -> String? {
        if route == .direct || (route == .lan && lan.flatMap(NetworkAddresses.numericEndpoint) == pending)
            || (route == .tailscale && tailscale == pending) {
            return pending
        }
        return nil
    }
}

struct NetworkAddresses: Encodable {
    let lan: String?
    let direct: [String]
    let tailscale: String?
    let discoveredTailscale: String?
    let allowsFallback: Bool
    private let noRelay: Bool?

    private enum CodingKeys: String, CodingKey {
        case lan, direct, tailscale
        case discoveredTailscale = "discovered_tailscale"
        case noRelay = "no_relay"
    }

    init(lan: String?, direct: [String], tailscale: String? = nil, discoveredTailscale: String? = nil, allowsFallback: Bool = true,
         remembered: String? = nil, allowsLocalNetwork: Bool = true) {
        self.lan = allowsLocalNetwork ? lan : nil
        let candidates = (remembered.map { [$0] } ?? []) + (allowsFallback ? direct.filter { $0 != remembered } : [])
        self.direct = allowsLocalNetwork ? candidates : candidates.filter { !Self.isPrivateEndpoint($0) }
        self.tailscale = tailscale
        self.discoveredTailscale = discoveredTailscale == tailscale ? nil : discoveredTailscale
        self.allowsFallback = allowsFallback
        noRelay = allowsFallback ? nil : true
    }

    var json: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func hasPath(relay: RelayConfiguration?) -> Bool {
        lan != nil || !direct.isEmpty || tailscale != nil || discoveredTailscale != nil || (allowsFallback && relay != nil)
    }

    private static func isPrivateEndpoint(_ endpoint: String) -> Bool {
        guard let separator = endpoint.lastIndex(of: ":") else { return false }
        let host = endpoint[..<separator]
        if host.hasPrefix("["), host.hasSuffix("]") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &address) == 1 else { return false }
            return withUnsafeBytes(of: address) { bytes in
                if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
                    return isPrivateIPv4(bytes[12], bytes[13])
                }
                return bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
            }
        }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        return octets.count == 4 && isPrivateIPv4(octets[0], octets[1])
    }

    private static func isPrivateIPv4(_ first: UInt8, _ second: UInt8) -> Bool {
        first == 10 || (first == 172 && (16...31).contains(second)) || (first == 192 && second == 168)
            || (first == 169 && second == 254)
    }

    static func numericEndpoint(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.utf8.contains(0), let separator = value.lastIndex(of: ":"),
              let port = UInt16(value[value.index(after: separator)...]), port != 0 else { return nil }
        let host = value[..<separator]
        if host.hasPrefix("["), host.hasSuffix("]") {
            let literal = host.dropFirst().dropLast()
            if literal.contains("."),
               !isIPv4Literal(literal.split(separator: ":").last ?? "") { return nil }
            var address = in6_addr()
            guard inet_pton(AF_INET6, String(literal), &address) == 1 else { return nil }
        } else {
            guard isIPv4Literal(host) else { return nil }
        }
        return "\(host):\(port)"
    }

    private static func isIPv4Literal(_ host: Substring) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { octet in
            (octet.count == 1 || octet.first != "0")
                && octet.utf8.allSatisfy { (48...57).contains($0) } && UInt8(octet) != nil
        }
    }

    static func deviceID(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count == 64, value.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return value.lowercased()
    }
}

struct RelayConfiguration: Equatable {
    let address: String
    let id: String

    init?(address: String, id: String) {
        guard let address = NetworkAddresses.numericEndpoint(address),
              let id = NetworkAddresses.deviceID(id) else { return nil }
        self.address = address
        self.id = id
    }
}
