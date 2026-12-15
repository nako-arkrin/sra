import Darwin
import Foundation

enum Tailscale {
    static func isIPv4(_ address: String) -> Bool {
        let octets = address.split(separator: ".").compactMap { UInt8($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
            && NetworkAddresses.numericEndpoint("\(address):1") != nil
    }

    static func isIPv6(_ address: String) -> Bool {
        var ip = in6_addr()
        guard inet_pton(AF_INET6, address, &ip) == 1 else { return false }
        return withUnsafeBytes(of: ip) { $0.prefix(6).elementsEqual([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) }
    }

    static func addresses(in interfaces: [(name: String, address: String)]) -> [String] {
        let tunnel = interfaces.filter { $0.name.hasPrefix("utun") }
        return tunnel.map(\.address).filter(isIPv4) + tunnel.map(\.address).filter(isIPv6)
    }

    static func endpoint(_ address: String) -> String? {
        guard let normalized = NetworkAddresses.numericEndpoint(address),
              let literal = normalized.split(separator: ":").first, isIPv4(String(literal)) else { return nil }
        return normalized
    }

    static func localIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return nil }
        defer { freeifaddrs(list) }
        var interfaces: [(name: String, address: String)] = []
        var entry: UnsafeMutablePointer<ifaddrs>? = list
        while let current = entry {
            let interface = current.pointee
            entry = interface.ifa_next
            guard interface.ifa_flags & UInt32(IFF_UP) != 0, let address = interface.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let literal = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                interfaces.append((String(cString: interface.ifa_name), literal))
            }
        }
        return addresses(in: interfaces).first(where: isIPv4)
    }
}

struct PairedTailscaleAddresses: Equatable {
    private(set) var endpoints: [String: String]

    init(_ stored: [String: String] = [:]) {
        endpoints = stored.compactMapValues(Tailscale.endpoint)
    }

    mutating func record(_ advertised: String?, for peer: String, trusted: Bool) {
        guard trusted, let advertised else { return }
        if advertised.isEmpty { endpoints.removeValue(forKey: peer) }
        else if let endpoint = Tailscale.endpoint(advertised) { endpoints[peer] = endpoint }
    }

    mutating func forget(_ peer: String) { endpoints.removeValue(forKey: peer) }

    mutating func retain(_ trusted: Set<String>) {
        endpoints = endpoints.filter { trusted.contains($0.key) }
    }
}
