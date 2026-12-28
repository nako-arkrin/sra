import Darwin
import Foundation

enum TailscalePath: Equatable, Sendable {
    case probing
    case direct(endpoint: String, rttMs: Int?)
    case relay(region: String, rttMs: Int?)
    case unknown
}

enum Tailscale {
    static let cliPaths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                           "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]

    private struct Status: Decodable {
        struct Node: Decodable {
            let ID: String?
            let Online: Bool?
            let TailscaleIPs: [String]?
        }

        let SelfNode: Node?
        let Peer: [String: Node]?

        enum CodingKeys: String, CodingKey {
            case SelfNode = "Self"
            case Peer
        }
    }

    static func onlinePeerIPv4s(from data: Data) -> [String] {
        parsePeerIPv4s(from: data) ?? []
    }

    private static func parsePeerIPv4s(from data: Data) -> [String]? {
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else { return nil }
        let own = Set(status.SelfNode?.TailscaleIPs ?? [])
        let peers = (status.Peer ?? [:]).values.filter {
            $0.Online == true && ($0.ID == nil || $0.ID != status.SelfNode?.ID)
        }
        return Set(peers.flatMap { $0.TailscaleIPs ?? [] }.filter { isIPv4($0) && !own.contains($0) }).sorted()
    }

    static func onlinePeerIPv4s(executables: [String] = cliPaths, timeoutMs: Int = 650) -> [String] {
        for path in executables where FileManager.default.isExecutableFile(atPath: path) {
            if let data = statusJSON(executable: path, timeoutMs: timeoutMs), let peers = parsePeerIPv4s(from: data) { return peers }
        }
        return []
    }

    private static func statusJSON(executable: String, timeoutMs: Int = 650) -> Data? {
        runCLI(executable: executable, arguments: ["status", "--json"], timeoutMs: timeoutMs, requireZeroExit: true)
    }

    static func probeDirectPath(peerIP: String, executables: [String] = cliPaths) async -> TailscalePath {
        guard isIPv4(peerIP) else { return .unknown }
        return await Task.detached(priority: .utility) {
            for path in executables where FileManager.default.isExecutableFile(atPath: path) {
                if let data = runCLI(executable: path,
                                     arguments: ["ping", "-c", "4", "--until-direct", "--timeout", "2s", peerIP],
                                     timeoutMs: 9_000, requireZeroExit: false) {
                    let parsed = parsePingOutput(String(decoding: data, as: UTF8.self))
                    if parsed != .unknown { return parsed }
                }
            }
            return .unknown
        }.value
    }

    static func parsePingOutput(_ output: String) -> TailscalePath {
        var latest: TailscalePath = .unknown
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let viaRange = line.range(of: " via "),
                  let inRange = line.range(of: " in ", range: viaRange.upperBound..<line.endIndex) else { continue }
            let via = String(line[viaRange.upperBound..<inRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let tail = String(line[inRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            let rttMs: Int?
            if tail.hasSuffix("ms"), let value = Double(tail.dropLast(2)) {
                rttMs = Int(value.rounded())
            } else if tail.hasSuffix("µs") || tail.hasSuffix("us") {
                rttMs = 0
            } else if tail.hasSuffix("s"), let value = Double(tail.dropLast(1)) {
                rttMs = Int((value * 1000).rounded())
            } else {
                rttMs = nil
            }
            if via.hasPrefix("DERP("), let close = via.firstIndex(of: ")") {
                let region = String(via[via.index(via.startIndex, offsetBy: 5)..<close])
                latest = .relay(region: region, rttMs: rttMs)
            } else if !via.isEmpty {
                latest = .direct(endpoint: via, rttMs: rttMs)
            }
        }
        return latest
    }

    private static func runCLI(executable: String, arguments: [String], timeoutMs: Int, requireZeroExit: Bool) -> Data? {
        let process = Process()
        let pipe = Pipe()
        let exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["TAILSCALE_BE_CLI"] = "1"
        process.environment = environment
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1, (try? process.run()) != nil else { return nil }
        try? pipe.fileHandleForWriting.close()
        defer {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while let timeout = remainingMilliseconds(until: deadline) {
            let ready = poll(&descriptor, 1, timeout)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            if count == 0 {
                let finished = exited.wait(timeout: deadline) == .success
                if requireZeroExit {
                    return (finished && process.terminationStatus == 0) ? data : nil
                }
                return data
            }
            guard count > 0, data.count + count <= 4 * 1024 * 1024 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data.isEmpty ? nil : (requireZeroExit ? nil : data)
    }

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

private func remainingMilliseconds(until deadline: DispatchTime) -> Int32? {
    let now = DispatchTime.now().uptimeNanoseconds
    guard now < deadline.uptimeNanoseconds else { return nil }
    return Int32((deadline.uptimeNanoseconds - now + 999_999) / 1_000_000)
}

private enum TailscalePresenceSocket {
    static let port: UInt16 = 42420
    static let query = Data("SRA-TS-DISCOVER-V1".utf8)

    static func address(_ ip: String, port: UInt16) -> sockaddr_in? {
        var value = sockaddr_in()
        value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        value.sin_family = sa_family_t(AF_INET)
        value.sin_port = port.bigEndian
        return inet_pton(AF_INET, ip, &value.sin_addr) == 1 ? value : nil
    }

    static func isLoopback(_ ip: String) -> Bool {
        ip.hasPrefix("127.") && address(ip, port: 0) != nil
    }

    static func eligible(_ ip: String, from local: String) -> Bool {
        isLoopback(local) ? isLoopback(ip) : Tailscale.isIPv4(ip)
    }

    static func bound(to ip: String, port: UInt16) -> Int32? {
        guard eligible(ip, from: ip), var address = address(ip, port: port) else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1, withUnsafePointer(to: &address, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    static func send(_ data: Data, from fd: Int32, to peer: sockaddr_in) {
        var address = peer
        let length = socklen_t(address.sin_len)
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                data.withUnsafeBytes { bytes in
                    _ = sendto(fd, bytes.baseAddress, bytes.count, 0, target, length)
                }
            }
        }
    }

    static func receive(from fd: Int32) -> (Data, sockaddr_in)? {
        var source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bytes = [UInt8](repeating: 0, count: 1025)
        let count = withUnsafeMutablePointer(to: &source) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(fd, &bytes, bytes.count, 0, $0, &length)
            }
        }
        guard count >= 0, source.sin_family == AF_INET else { return nil }
        return (Data(bytes.prefix(count)), source)
    }

    static func ip(of peer: sockaddr_in) -> String {
        var ip = peer.sin_addr
        var bytes = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &ip, &bytes, socklen_t(bytes.count)) != nil else { return "" }
        return String(cString: bytes)
    }
}

struct TailscalePresence: Codable, Sendable {
    let v: Int
    let id: String
    let name: String
    let port: UInt16
}

struct TailscaleDiscoveredHost: Sendable {
    let id: String
    let name: String
    let endpoint: String
}

final class TailscalePresenceResponder {
    private let source: DispatchSourceRead
    private let stopped = DispatchSemaphore(value: 0)
    let port: UInt16

    init?(localIP: String, presencePort: UInt16 = 42420, id: String, name: String, quicPort: UInt16) {
        let presence = TailscalePresence(v: 1, id: id, name: name, port: quicPort)
        guard let data = try? JSONEncoder().encode(presence),
              let fd = TailscalePresenceSocket.bound(to: localIP, port: presencePort) else { return nil }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &bound, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }) == 0 else {
            close(fd)
            return nil
        }
        port = UInt16(bigEndian: bound.sin_port)
        let queue = DispatchQueue(label: "io.github.nako-arkrin.sra.tailscale-presence", qos: .utility)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            if let (query, sender) = TailscalePresenceSocket.receive(from: fd),
               query == TailscalePresenceSocket.query,
               TailscalePresenceSocket.eligible(TailscalePresenceSocket.ip(of: sender), from: localIP) {
                TailscalePresenceSocket.send(data, from: fd, to: sender)
            }
        }
        source.setCancelHandler { [stopped] in
            close(fd)
            stopped.signal()
        }
        source.resume()
    }

    deinit {
        source.cancel()
        stopped.wait()
    }
}

struct TailscalePresenceSharing {
    private struct Binding: Equatable {
        let ip: String
        let quicPort: UInt16
    }

    private var binding: Binding?
    private var responder: TailscalePresenceResponder?

    mutating func sync(localIP: String?, hostPort: UInt16?,
                       start: (String, UInt16) -> TailscalePresenceResponder?) {
        guard let localIP, Tailscale.isIPv4(localIP), let hostPort else {
            stop()
            return
        }
        let requested = Binding(ip: localIP, quicPort: hostPort)
        guard requested != binding else { return }
        stop()
        responder = start(localIP, hostPort)
        if responder != nil { binding = requested }
    }

    mutating func stop() {
        responder = nil
        binding = nil
    }
}

struct TailscalePresenceClient: Sendable {
    var peerIPv4s: @Sendable () -> [String] = { Tailscale.onlinePeerIPv4s() }
    var port = TailscalePresenceSocket.port

    func discover(localIP: String, ownID: String) async -> [TailscaleDiscoveredHost] {
        await Task.detached(priority: .utility) {
            query(localIP: localIP, ownID: ownID)
        }.value
    }

    private func query(localIP: String, ownID: String) -> [TailscaleDiscoveredHost] {
        guard let fd = TailscalePresenceSocket.bound(to: localIP, port: 0) else { return [] }
        defer { close(fd) }
        var pending = Set(peerIPv4s().filter {
            ($0 != localIP || TailscalePresenceSocket.isLoopback(localIP))
                && TailscalePresenceSocket.eligible($0, from: localIP)
        })
        for ip in pending {
            if let peer = TailscalePresenceSocket.address(ip, port: port) {
                TailscalePresenceSocket.send(TailscalePresenceSocket.query, from: fd, to: peer)
            }
        }
        let deadline = DispatchTime.now() + .milliseconds(500)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var found: [TailscaleDiscoveredHost] = []
        while !pending.isEmpty, let timeout = remainingMilliseconds(until: deadline),
              poll(&descriptor, 1, timeout) > 0 {
            guard let (data, source) = TailscalePresenceSocket.receive(from: fd) else { break }
            let ip = TailscalePresenceSocket.ip(of: source)
            guard source.sin_port == port.bigEndian, pending.contains(ip),
                  data.count <= 1024, let host = try? JSONDecoder().decode(TailscalePresence.self, from: data),
                  host.v == 1, let id = NetworkAddresses.deviceID(host.id), id != ownID,
                  !host.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  host.name.utf8.count <= 120, host.port != 0 else { continue }
            pending.remove(ip)
            found.append(.init(id: id, name: host.name, endpoint: "\(ip):\(host.port)"))
        }
        return found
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

    func candidates(for peer: String, discovery: TailscaleDiscoveredHost?, trusted: Bool)
        -> (saved: String?, discovered: String?) {
        (trusted ? endpoints[peer] : nil,
         discovery.flatMap { $0.id == peer ? Tailscale.endpoint($0.endpoint) : nil })
    }

    mutating func forget(_ peer: String) { endpoints.removeValue(forKey: peer) }

    mutating func retain(_ trusted: Set<String>) {
        endpoints = endpoints.filter { trusted.contains($0.key) }
    }
}
