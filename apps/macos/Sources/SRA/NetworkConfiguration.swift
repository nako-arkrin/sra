import Darwin
import Foundation

enum ConnectionRoute: String {
    case lan, direct, relay

    static func confirmedDirectAddress(_ pending: String, lan: String?, via route: Self?) -> String? {
        if route == .direct || (route == .lan && lan.flatMap(NetworkAddresses.numericEndpoint) == pending) {
            return pending
        }
        return nil
    }
}

struct NetworkAddresses: Encodable {
    let lan: String?
    let direct: [String]
    let allowsFallback: Bool

    private enum CodingKeys: String, CodingKey { case lan, direct }

    init(lan: String?, direct: [String], allowsFallback: Bool = true) {
        self.lan = lan
        self.direct = allowsFallback ? direct : []
        self.allowsFallback = allowsFallback
    }

    var json: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func hasPath(relay: RelayConfiguration?) -> Bool {
        lan != nil || !direct.isEmpty || (allowsFallback && relay != nil)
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
