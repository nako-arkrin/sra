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

    init(lan: String?, direct: [String], signaledDirect: [String] = [],
         tailscale: String? = nil, discoveredTailscale: String? = nil, allowsFallback: Bool = true,
         remembered: String? = nil, allowsLocalNetwork: Bool = true) {
        self.lan = allowsLocalNetwork ? lan : nil
        var automaticCandidates: [String] = []
        for endpoint in signaledDirect where !automaticCandidates.contains(endpoint) {
            automaticCandidates.append(endpoint)
        }
        if let remembered, !automaticCandidates.contains(remembered) {
            automaticCandidates.append(remembered)
        }
        let fallbackCandidates = allowsFallback
            ? direct.filter { !automaticCandidates.contains($0) }
            : []
        let candidates = automaticCandidates + fallbackCandidates
        let filtered = allowsLocalNetwork ? candidates : candidates.filter { !Self.isPrivateEndpoint($0) }
        self.direct = Array(filtered.prefix(4))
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

    static func directEndpoint(_ input: String) -> String? {
        if let numeric = numericEndpoint(input) { return numeric }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.utf8.contains(0), let separator = value.lastIndex(of: ":"),
              let port = UInt16(value[value.index(after: separator)...]), port != 0 else { return nil }
        var host = value[..<separator].lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 253, !host.contains("["), !host.contains("]"), !host.contains(":") else {
            return nil
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { return nil }
        // Reject dotted all-numeric inputs that failed numericEndpoint (e.g. 999.999.999.999).
        if labels.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) { return nil }
        return "\(host):\(port)"
    }

    static func resolveDirectEndpoints(_ endpoint: String) async -> [String] {
        if let numeric = numericEndpoint(endpoint) { return [numeric] }
        guard let normalized = directEndpoint(endpoint),
              let separator = normalized.lastIndex(of: ":") else { return [] }
        let host = String(normalized[..<separator])
        let port = String(normalized[normalized.index(after: separator)...])
        return await Task.detached(priority: .userInitiated) {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_DGRAM
            hints.ai_protocol = IPPROTO_UDP
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, port, &hints, &result) == 0, let head = result else { return [] }
            defer { freeaddrinfo(head) }
            var resolved: [String] = []
            var seen: Set<String> = []
            var cursor: UnsafeMutablePointer<addrinfo>? = head
            while let entry = cursor {
                defer { cursor = entry.pointee.ai_next }
                guard let sockaddr = entry.pointee.ai_addr else { continue }
                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(sockaddr, entry.pointee.ai_addrlen, &hostBuffer, socklen_t(hostBuffer.count),
                                  nil, 0, NI_NUMERICHOST) == 0 else { continue }
                let ip = String(cString: hostBuffer)
                let candidate = entry.pointee.ai_family == AF_INET6 ? "[\(ip)]:\(port)" : "\(ip):\(port)"
                if let valid = numericEndpoint(candidate), seen.insert(valid).inserted {
                    resolved.append(valid)
                }
            }
            return resolved
        }.value
    }

    static func deviceID(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count == 64, value.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return value.lowercased()
    }

    static func shortPairingCode(for id: String) -> String? {
        guard let normalized = deviceID(id) else { return nil }
        let upper = normalized.prefix(8).uppercased()
        return "\(upper.prefix(4))-\(upper.suffix(4))"
    }

    static func shortPairingPrefix(_ input: String) -> String? {
        let cleaned = input
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard (6...63).contains(cleaned.utf8.count), cleaned.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return cleaned.lowercased()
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

enum PublicAddressProbe {
    static let defaultSTUNServers: [(host: String, port: UInt16)] = [
        ("stun.cloudflare.com", 3478),
        ("stun.miwifi.com", 3478),
        ("stun.l.google.com", 19302),
    ]

    static func localGlobalIPv6Addresses() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let head = interfaces else { return [] }
        defer { freeifaddrs(head) }
        var found: Set<String> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            let isGlobal = withUnsafeBytes(of: sin6.sin6_addr) { bytes -> Bool in
                guard bytes.count == 16 else { return false }
                // Exclude documentation prefix 2001:db8::/32; accept global unicast 2000::/3.
                if bytes[0] == 0x20, bytes[1] == 0x01, bytes[2] == 0x0d, bytes[3] == 0xb8 { return false }
                return (bytes[0] & 0xe0) == 0x20
            }
            guard isGlobal else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(buffer.count)) != nil else { continue }
            found.insert(String(cString: buffer))
        }
        return found.sorted()
    }

    static func probeIPv4(servers: [(host: String, port: UInt16)] = defaultSTUNServers,
                          timeoutSeconds: Int = 2) async -> String? {
        for server in servers {
            if let ip = await querySTUN(host: server.host, port: server.port, timeoutSeconds: timeoutSeconds) {
                return ip
            }
        }
        return nil
    }

    private static func querySTUN(host: String, port: UInt16, timeoutSeconds: Int) async -> String? {
        await Task.detached(priority: .utility) {
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_DGRAM
            hints.ai_protocol = IPPROTO_UDP
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, String(port), &hints, &result) == 0, let head = result else { return nil }
            defer { freeaddrinfo(head) }
            guard let addr = head.pointee.ai_addr else { return nil }
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            var tv = timeval(tv_sec: max(1, timeoutSeconds), tv_usec: 0)
            _ = withUnsafeBytes(of: &tv) {
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0.baseAddress, socklen_t($0.count))
            }
            var request = [UInt8](repeating: 0, count: 20)
            request[0] = 0x00; request[1] = 0x01 // Binding Request
            request[4] = 0x21; request[5] = 0x12; request[6] = 0xa4; request[7] = 0x42 // Magic cookie
            for i in 8..<20 { request[i] = UInt8.random(in: 0...255) }
            let sent = request.withUnsafeBytes {
                sendto(fd, $0.baseAddress, $0.count, 0, addr, head.pointee.ai_addrlen)
            }
            guard sent == request.count else { return nil }
            var response = [UInt8](repeating: 0, count: 256)
            let received = response.withUnsafeMutableBytes {
                recv(fd, $0.baseAddress, $0.count, 0)
            }
            guard received >= 20,
                  response[0] == 0x01, response[1] == 0x01, // Binding Success Response
                  response[4..<20].elementsEqual(request[4..<20]) else { return nil }
            return parseSTUNIPv4(response.prefix(received))
        }.value
    }

    static func parseSTUNIPv4(_ bytes: ArraySlice<UInt8>) -> String? {
        let base = bytes.startIndex
        guard bytes.count >= 20 else { return nil }
        let msgLength = Int(bytes[base + 2]) << 8 | Int(bytes[base + 3])
        let end = min(bytes.count, 20 + msgLength)
        var offset = 20
        var fallback: String?
        while offset + 4 <= end {
            let attrType = UInt16(bytes[base + offset]) << 8 | UInt16(bytes[base + offset + 1])
            let attrLen = Int(bytes[base + offset + 2]) << 8 | Int(bytes[base + offset + 3])
            offset += 4
            guard offset + attrLen <= end else { break }
            if (attrType == 0x0020 || attrType == 0x0001), attrLen >= 8, bytes[base + offset + 1] == 0x01 {
                let b0 = bytes[base + offset + 4] ^ (attrType == 0x0020 ? 0x21 : 0)
                let b1 = bytes[base + offset + 5] ^ (attrType == 0x0020 ? 0x12 : 0)
                let b2 = bytes[base + offset + 6] ^ (attrType == 0x0020 ? 0xa4 : 0)
                let b3 = bytes[base + offset + 7] ^ (attrType == 0x0020 ? 0x42 : 0)
                let ip = "\(b0).\(b1).\(b2).\(b3)"
                if attrType == 0x0020 { return ip }
                fallback = ip
            }
            offset += (attrLen + 3) & ~3
        }
        return fallback
    }
}
