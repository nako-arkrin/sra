import CryptoKit
import Darwin
import Foundation

struct CloudflareSignalingConfiguration: Equatable, Sendable {
    let baseURL: URL
    let token: String?

    var urlString: String { baseURL.absoluteString }

    init?(urlString: String, token: String? = nil) {
        var raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard !raw.isEmpty,
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.query == nil,
              components.fragment == nil else { return nil }
        if scheme == "http" {
            guard host == "localhost" || host == "127.0.0.1" || host == "::1" else { return nil }
        } else if scheme != "https" {
            return nil
        }
        guard let normalized = components.url else { return nil }
        self.baseURL = normalized
        let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.token = trimmedToken.isEmpty ? nil : trimmedToken
    }

    func httpURL(path: String) -> URL? {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let basePath = components?.path ?? ""
        components?.path = basePath + (path.hasPrefix("/") ? path : "/\(path)")
        return components?.url
    }

    func webSocketURL(path: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = components.scheme?.lowercased() == "https" ? "wss" : "ws"
        let basePath = components.path
        components.path = basePath + (path.hasPrefix("/") ? path : "/\(path)")
        return components.url
    }
}

enum CloudflareSignalingState: Equatable, Sendable {
    case off
    case connecting
    case connected
    case failed(String)
}

struct SignalingIdentity: Sendable {
    private let seed: Data
    let pubkeyHex: String
    let deviceID: String

    init?(seed: Data) {
        guard seed.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        self.seed = seed
        let pub = key.publicKey.rawRepresentation
        self.pubkeyHex = pub.map { String(format: "%02x", $0) }.joined()
        self.deviceID = SHA256.hash(data: pub).map { String(format: "%02x", $0) }.joined()
    }

    func signedRequest(url: URL, role: String, hostID: String, token: String?,
                       nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> URLRequest? {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        let timestamp = String(nowMs)
        let message = Data("sra-signal-v1|\(role)|\(hostID)|\(timestamp)".utf8)
        guard let signature = try? key.signature(for: message) else { return nil }
        let sigHex = signature.map { String(format: "%02x", $0) }.joined()
        var request = URLRequest(url: url)
        request.setValue(pubkeyHex, forHTTPHeaderField: "X-SRA-Pubkey")
        request.setValue(timestamp, forHTTPHeaderField: "X-SRA-Timestamp")
        request.setValue(sigHex, forHTTPHeaderField: "X-SRA-Signature")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

enum SignalingUDPPunch {
    static let probePrefix = Data("SRA-CF-PUNCH\0".utf8) // 13 bytes + 16-byte token = 29 bytes
    static let ackPrefix = Data("SRA-CF-ACK\0\0\0".utf8) // 13 bytes + 16-byte token = 29 bytes
    static let controlPrefix = Data("SRA-CF-".utf8)

    static let stunServers: [(host: String, port: UInt16)] = [
        ("stun.cloudflare.com", 3478),
        ("stun.chat.bilibili.com", 3478),
        ("stun.miwifi.com", 3478),
    ]

    static func decodeHexToken(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard clean.utf8.count == 32 else { return nil }
        var out = Data(capacity: 16)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    static func bindUDPSocketIPv4(loopbackOnly: Bool = false) -> (fd: Int32, port: UInt16)? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        flags = fcntl(fd, F_GETFD, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: loopbackOnly ? UInt32(INADDR_LOOPBACK).bigEndian : INADDR_ANY)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            return nil
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard got == 0 else {
            Darwin.close(fd)
            return nil
        }
        return (fd, UInt16(bigEndian: actual.sin_port))
    }

    static func parseIPv4SockAddr(_ endpoint: String) -> sockaddr_in? {
        guard let numeric = NetworkAddresses.numericEndpoint(endpoint),
              !numeric.hasPrefix("["),
              let colon = numeric.lastIndex(of: ":"),
              let port = UInt16(numeric[numeric.index(after: colon)...]), port != 0 else { return nil }
        let ip = String(numeric[..<colon])
        var inAddr = in_addr()
        guard inet_pton(AF_INET, ip, &inAddr) == 1 else { return nil }
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        sin.sin_addr = inAddr
        return sin
    }

    static func formatIPv4SockAddr(_ addr: sockaddr_in) -> String? {
        var copy = addr.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &copy, &buf, socklen_t(buf.count)) != nil else { return nil }
        return "\(String(cString: buf)):\(UInt16(bigEndian: addr.sin_port))"
    }

    static func parseSTUNMappedEndpoint(_ bytes: ArraySlice<UInt8>) -> String? {
        let base = bytes.startIndex
        guard bytes.count >= 20,
              bytes[base] == 0x01, bytes[base + 1] == 0x01 else { return nil }
        let msgLen = (Int(bytes[base + 2]) << 8) | Int(bytes[base + 3])
        let end = min(bytes.endIndex, base + 20 + msgLen)
        var offset = base + 20
        var fallback: String?
        while offset + 4 <= end {
            let attrType = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            let attrLen = (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            let valueStart = offset + 4
            guard valueStart + attrLen <= end else { break }
            if (attrType == 0x0020 || attrType == 0x0001) && attrLen >= 8 && bytes[valueStart + 1] == 0x01 {
                let rawPort = (UInt16(bytes[valueStart + 2]) << 8) | UInt16(bytes[valueStart + 3])
                let port = attrType == 0x0020 ? (rawPort ^ 0x2112) : rawPort
                let cookie: [UInt8] = attrType == 0x0020 ? [0x21, 0x12, 0xa4, 0x42] : [0, 0, 0, 0]
                let a = bytes[valueStart + 4] ^ cookie[0]
                let b = bytes[valueStart + 5] ^ cookie[1]
                let c = bytes[valueStart + 6] ^ cookie[2]
                let d = bytes[valueStart + 7] ^ cookie[3]
                if port != 0 {
                    let formatted = "\(a).\(b).\(c).\(d):\(port)"
                    if attrType == 0x0020 { return formatted }
                    fallback = formatted
                }
            }
            let padded = (attrLen + 3) & ~3
            offset = valueStart + padded
        }
        return fallback
    }

    private static func localNonTailscaleIPv4s() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let head = interfaces else { return [] }
        defer { freeifaddrs(head) }
        var out: Set<String> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let ipBytes = withUnsafeBytes(of: sin.sin_addr) { Array($0) }
            guard ipBytes.count == 4 else { continue }
            // Exclude Tailscale/CGNAT 100.64.0.0/10 and link-local 169.254.0.0/16
            if ipBytes[0] == 100 && (64...127).contains(ipBytes[1]) { continue }
            if ipBytes[0] == 169 && ipBytes[1] == 254 { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(buf.count)) != nil else { continue }
            out.insert(String(cString: buf))
        }
        return out.sorted()
    }

    static func gatherCandidates(on fd: Int32, localPort: UInt16,
                                 servers: [(host: String, port: UInt16)] = stunServers,
                                 timeoutMs: Int = 550) -> [String] {
        var candidates: [String] = []
        var seen: Set<String> = []
        var txnIDs: [[UInt8]] = []

        for server in servers {
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_DGRAM
            hints.ai_protocol = IPPROTO_UDP
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(server.host, String(server.port), &hints, &res) == 0, let head = res else { continue }
            defer { freeaddrinfo(head) }
            guard let dst = head.pointee.ai_addr else { continue }
            var req = [UInt8](repeating: 0, count: 20)
            req[0] = 0x00; req[1] = 0x01
            req[4] = 0x21; req[5] = 0x12; req[6] = 0xa4; req[7] = 0x42
            for i in 8..<20 { req[i] = UInt8.random(in: 0...255) }
            txnIDs.append(Array(req[4..<20]))
            _ = req.withUnsafeBytes {
                sendto(fd, $0.baseAddress, $0.count, 0, dst, head.pointee.ai_addrlen)
            }
        }

        let start = DispatchTime.now().uptimeNanoseconds
        var deadlineNs = start + UInt64(max(50, timeoutMs)) * 1_000_000
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buf = [UInt8](repeating: 0, count: 512)
        while !txnIDs.isEmpty {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNs { break }
            let remainMs = Int32(min(Int64(Int32.max), Int64((deadlineNs - now) / 1_000_000) + 1))
            if Darwin.poll(&pfd, 1, remainMs) <= 0 { break }
            while true {
                let n = buf.withUnsafeMutableBytes {
                    recvfrom(fd, $0.baseAddress, $0.count, 0, nil, nil)
                }
                if n < 20 { break }
                let header = Array(buf[4..<20])
                guard txnIDs.contains(header),
                      let mapped = parseSTUNMappedEndpoint(buf.prefix(n)) else { continue }
                if seen.insert(mapped).inserted {
                    candidates.append(mapped)
                    // Give secondary STUN servers up to 70ms to report a different port (symmetric NAT check).
                    let settle = DispatchTime.now().uptimeNanoseconds + 70_000_000
                    if settle < deadlineNs { deadlineNs = settle }
                }
            }
        }

        for lanIP in localNonTailscaleIPv4s() {
            let ep = "\(lanIP):\(localPort)"
            if seen.insert(ep).inserted {
                candidates.append(ep)
            }
        }
        return candidates
    }

    struct PunchOutcome: Sendable {
        let peerAddr: sockaddr_in
        let peerEndpoint: String
        let initialQuicPacket: Data?
    }

    static func punchHole(on fd: Int32, peerCandidates: [String], token: Data,
                          timeoutMs: Int = 2_000) -> PunchOutcome? {
        guard token.count == 16 else { return nil }
        let targets = peerCandidates.compactMap(parseIPv4SockAddr)
        guard !targets.isEmpty else { return nil }

        let probePacket = probePrefix + token
        let ackPacket = ackPrefix + token

        func sendPacket(_ packet: Data, to target: sockaddr_in) {
            var dst = target
            _ = packet.withUnsafeBytes { raw in
                withUnsafePointer(to: &dst) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        let deadlineNs = startNs + UInt64(max(150, timeoutMs)) * 1_000_000
        var nextSendNs = startNs
        var lockedPeer: sockaddr_in?
        var receivedProbe = false
        var receivedAck = false
        var initialQuic: Data?
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 2048)

        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNs { break }
            if now >= nextSendNs {
                if let peer = lockedPeer {
                    sendPacket(probePacket, to: peer)
                    if receivedProbe { sendPacket(ackPacket, to: peer) }
                } else {
                    for target in targets { sendPacket(probePacket, to: target) }
                }
                nextSendNs = now + 45_000_000
            }

            let waitNs = min(deadlineNs, nextSendNs) - now
            let waitMs = Int32(max(1, min(45, waitNs / 1_000_000)))
            if Darwin.poll(&pfd, 1, waitMs) > 0 {
                while true {
                    var sender = sockaddr_in()
                    var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let count = buffer.withUnsafeMutableBytes { raw in
                        withUnsafeMutablePointer(to: &sender) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                recvfrom(fd, raw.baseAddress, raw.count, 0, $0, &senderLen)
                            }
                        }
                    }
                    if count <= 0 { break }
                    guard sender.sin_family == sa_family_t(AF_INET) else { continue }
                    let packet = Data(buffer.prefix(count))
                    if count == 29 && packet.starts(with: probePrefix) && packet.suffix(16) == token {
                        lockedPeer = sender
                        receivedProbe = true
                        for _ in 0..<3 { sendPacket(ackPacket, to: sender) }
                        if receivedAck { break }
                    } else if count == 29 && packet.starts(with: ackPrefix) && packet.suffix(16) == token {
                        lockedPeer = sender
                        receivedAck = true
                        for _ in 0..<2 { sendPacket(ackPacket, to: sender) }
                        break
                    } else if !packet.starts(with: controlPrefix) && count >= 32 {
                        // Peer already finished punching and sent its first QUIC Initial datagram!
                        if lockedPeer == nil {
                            let matchesCandidate = targets.contains {
                                $0.sin_addr.s_addr == sender.sin_addr.s_addr && $0.sin_port == sender.sin_port
                            }
                            guard matchesCandidate else { continue }
                            lockedPeer = sender
                        }
                        if let peer = lockedPeer,
                           peer.sin_addr.s_addr == sender.sin_addr.s_addr,
                           peer.sin_port == sender.sin_port {
                            initialQuic = packet
                            receivedAck = true
                            break
                        }
                    }
                }
            }
            if let peer = lockedPeer, (receivedAck || initialQuic != nil),
               let formatted = formatIPv4SockAddr(peer) {
                return PunchOutcome(peerAddr: peer, peerEndpoint: formatted, initialQuicPacket: initialQuic)
            }
        }
        // If we received valid authenticated probes from peer right before timeout, send final ACKs and use it.
        if let peer = lockedPeer, receivedProbe, let formatted = formatIPv4SockAddr(peer) {
            for _ in 0..<2 { sendPacket(ackPacket, to: peer) }
            return PunchOutcome(peerAddr: peer, peerEndpoint: formatted, initialQuicPacket: initialQuic)
        }
        return nil
    }
}

final class SignalingUDPBridge: @unchecked Sendable {
    let localEndpoint: String
    let remoteEndpoint: String

    private let queue = DispatchQueue(label: "SRA.SignalingUDPBridge", qos: .userInteractive)
    private let lock = NSLock()
    private var closed = false
    private var punchedSource: DispatchSourceRead?
    private var bridgeSource: DispatchSourceRead?
    private var idleTimer: DispatchSourceTimer?

    init?(punchedFD: Int32, outcome: SignalingUDPPunch.PunchOutcome, hostQuicPort: UInt16?) {
        guard let (bridgeFD, bridgePort) = SignalingUDPPunch.bindUDPSocketIPv4(loopbackOnly: true) else {
            Darwin.close(punchedFD)
            return nil
        }
        if let hostQuicPort {
            var target = sockaddr_in()
            target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = hostQuicPort.bigEndian
            target.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
            let connected = withUnsafePointer(to: &target) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(bridgeFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else {
                Darwin.close(bridgeFD)
                Darwin.close(punchedFD)
                return nil
            }
        }

        self.localEndpoint = "127.0.0.1:\(bridgePort)"
        self.remoteEndpoint = outcome.peerEndpoint
        let peerAddr = outcome.peerAddr
        let isHostBridge = hostQuicPort != nil
        var latchedClientAddr: sockaddr_in?
        var lastActivityNs = DispatchTime.now().uptimeNanoseconds

        if isHostBridge, let firstPacket = outcome.initialQuicPacket {
            _ = firstPacket.withUnsafeBytes {
                Darwin.send(bridgeFD, $0.baseAddress, $0.count, 0)
            }
        }

        let pSource = DispatchSource.makeReadSource(fileDescriptor: punchedFD, queue: queue)
        let bSource = DispatchSource.makeReadSource(fileDescriptor: bridgeFD, queue: queue)

        // Both sources run on the same serial queue. Reuse one datagram buffer
        // and yield between batches so video cannot starve reverse input/ACKs.
        var buf = [UInt8](repeating: 0, count: 65_535)
        let batchLimit = 32
        pSource.setEventHandler {
            for _ in 0..<batchLimit {
                var sender = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBytes { raw in
                    withUnsafeMutablePointer(to: &sender) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            recvfrom(punchedFD, raw.baseAddress, raw.count, 0, $0, &senderLen)
                        }
                    }
                }
                if n <= 0 { break }
                guard sender.sin_addr.s_addr == peerAddr.sin_addr.s_addr,
                      sender.sin_port == peerAddr.sin_port else { continue }
                if n == 29 && Data(buf.prefix(7)) == SignalingUDPPunch.controlPrefix {
                    continue
                }
                lastActivityNs = DispatchTime.now().uptimeNanoseconds
                if isHostBridge {
                    _ = buf.withUnsafeBytes { Darwin.send(bridgeFD, $0.baseAddress, n, 0) }
                } else if var client = latchedClientAddr {
                    _ = buf.withUnsafeBytes { raw in
                        withUnsafePointer(to: &client) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(bridgeFD, raw.baseAddress, n, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
        }
        pSource.setCancelHandler { Darwin.close(punchedFD) }

        bSource.setEventHandler {
            var dst = peerAddr
            for _ in 0..<batchLimit {
                var sender = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBytes { raw in
                    withUnsafeMutablePointer(to: &sender) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            recvfrom(bridgeFD, raw.baseAddress, raw.count, 0, $0, &senderLen)
                        }
                    }
                }
                if n <= 0 { break }
                if !isHostBridge {
                    guard sender.sin_family == sa_family_t(AF_INET),
                          sender.sin_addr.s_addr == UInt32(INADDR_LOOPBACK).bigEndian else { continue }
                    latchedClientAddr = sender
                }
                lastActivityNs = DispatchTime.now().uptimeNanoseconds
                _ = buf.withUnsafeBytes { raw in
                    withUnsafePointer(to: &dst) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(punchedFD, raw.baseAddress, n, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
        bSource.setCancelHandler { Darwin.close(bridgeFD) }

        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        watchdog.schedule(deadline: .now() + .seconds(15), repeating: .seconds(15))
        watchdog.setEventHandler { [weak self] in
            let idleSeconds = (DispatchTime.now().uptimeNanoseconds - lastActivityNs) / 1_000_000_000
            if idleSeconds >= 70 {
                self?.close()
            }
        }

        self.punchedSource = pSource
        self.bridgeSource = bSource
        self.idleTimer = watchdog
        pSource.resume()
        bSource.resume()
        watchdog.resume()
    }

    var isClosed: Bool { lock.withLock { closed } }

    func close() {
        let (p, b, t): (DispatchSourceRead?, DispatchSourceRead?, DispatchSourceTimer?) = lock.withLock {
            if closed { return (nil, nil, nil) }
            closed = true
            let current = (punchedSource, bridgeSource, idleTimer)
            punchedSource = nil
            bridgeSource = nil
            idleTimer = nil
            return current
        }
        t?.cancel()
        p?.cancel()
        b?.cancel()
    }

    deinit { close() }
}

struct CloudflareHostPresence: Equatable, Sendable {
    let hostID: String
    let name: String
    let directEndpoints: [String]
}

final class CloudflareHostSignalingDaemon: @unchecked Sendable {
    private let config: CloudflareSignalingConfiguration
    private let identity: SignalingIdentity
    private let hostName: String
    private let hostQuicPort: UInt16
    private let onStateChange: @Sendable (CloudflareSignalingState) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var mappedPublicEndpoint: String?
    private var runTask: Task<Void, Never>?
    private var activeSocket: URLSessionWebSocketTask?
    private var bridges: [SignalingUDPBridge] = []

    init(config: CloudflareSignalingConfiguration, identity: SignalingIdentity,
         hostName: String, hostQuicPort: UInt16,
         initialMappedEndpoint: String? = nil,
         onStateChange: @escaping @Sendable (CloudflareSignalingState) -> Void) {
        self.config = config
        self.identity = identity
        self.hostName = hostName
        self.hostQuicPort = hostQuicPort
        self.mappedPublicEndpoint = initialMappedEndpoint.flatMap(NetworkAddresses.numericEndpoint)
        self.onStateChange = onStateChange
        self.runTask = Task.detached(priority: .utility) { [weak self] in
            await self?.runLoop()
        }
    }

    func updateMappedPublicEndpoint(_ endpoint: String?) {
        let normalized = endpoint.flatMap(NetworkAddresses.numericEndpoint)
        let wsToNotify: URLSessionWebSocketTask? = lock.withLock {
            guard !stopped, mappedPublicEndpoint != normalized else { return nil }
            mappedPublicEndpoint = normalized
            return activeSocket
        }
        guard let ws = wsToNotify, let announceText = buildAnnounceJSON() else { return }
        Task.detached(priority: .utility) {
            try? await ws.send(.string(announceText))
        }
    }

    func stop() {
        let (task, ws, activeBridges): (Task<Void, Never>?, URLSessionWebSocketTask?, [SignalingUDPBridge]) = lock.withLock {
            if stopped { return (nil, nil, []) }
            stopped = true
            let current = (runTask, activeSocket, bridges)
            runTask = nil
            activeSocket = nil
            bridges = []
            return current
        }
        task?.cancel()
        ws?.cancel(with: .goingAway, reason: nil)
        for bridge in activeBridges { bridge.close() }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func directPublicEndpoints() -> [String] {
        var out: [String] = []
        if let mapped = lock.withLock({ mappedPublicEndpoint }) {
            out.append(mapped)
        }
        for ip in PublicAddressProbe.localGlobalIPv6Addresses() {
            let ep = "[\(ip)]:\(hostQuicPort)"
            if !out.contains(ep) {
                out.append(ep)
            }
            if out.count >= 4 { break }
        }
        return out
    }

    private func buildAnnounceJSON() -> String? {
        let endpoints = directPublicEndpoints()
        let announce: [String: Any] = [
            "type": "announce",
            "name": hostName,
            "direct": endpoints,
            "ipv6": endpoints,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: announce) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func runLoop() async {
        var backoffMs = 1_500
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        while !isStopped && !Task.isCancelled {
            onStateChange(.connecting)
            guard let wsURL = config.webSocketURL(path: "/v1/host/\(identity.deviceID)"),
                  let request = identity.signedRequest(url: wsURL, role: "host", hostID: identity.deviceID,
                                                       token: config.token) else {
                onStateChange(.failed("Invalid signaling URL"))
                return
            }

            let ws = session.webSocketTask(with: request)
            lock.withLock { activeSocket = ws }
            ws.resume()

            let connectedOk = await sendAnnounceAndServe(ws: ws)
            ws.cancel(with: .normalClosure, reason: nil)
            lock.withLock { if activeSocket === ws { activeSocket = nil } }

            if isStopped || Task.isCancelled { break }
            if connectedOk {
                backoffMs = 1_500
            } else {
                onStateChange(.failed("Reconnecting…"))
            }
            try? await Task.sleep(for: .milliseconds(backoffMs))
            backoffMs = min(15_000, backoffMs * 2)
        }
    }

    private func sendAnnounceAndServe(ws: URLSessionWebSocketTask) async -> Bool {
        guard let announceText = buildAnnounceJSON() else { return false }
        do {
            try await ws.send(.string(announceText))
        } catch {
            return false
        }

        var confirmed = false
        let pingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                if Task.isCancelled { break }
                try? await ws.send(.string(#"{"type":"ping"}"#))
            }
        }
        defer { pingTask.cancel() }

        while !isStopped && !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await ws.receive()
            } catch {
                return confirmed
            }
            let text: String
            switch message {
            case .string(let s): text = s
            case .data(let d): text = String(decoding: d, as: UTF8.self)
            @unknown default: continue
            }
            guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                  let type = json["type"] as? String else { continue }
            if type == "announced" {
                confirmed = true
                onStateChange(.connected)
            } else if type == "punch_request",
                      let sessionID = json["session_id"] as? String,
                      let tokenHex = json["token"] as? String,
                      let token = SignalingUDPPunch.decodeHexToken(tokenHex) {
                let peerCandidates = (json["candidates"] as? [String]) ?? []
                handlePunchRequest(ws: ws, sessionID: sessionID, tokenHex: tokenHex,
                                   token: token, peerCandidates: peerCandidates)
            }
        }
        return confirmed
    }

    private func handlePunchRequest(ws: URLSessionWebSocketTask, sessionID: String,
                                    tokenHex: String, token: Data, peerCandidates: [String]) {
        let hostPort = self.hostQuicPort
        let directEndpoints = directPublicEndpoints()
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self, !self.isStopped,
                  let (fd, localPort) = SignalingUDPPunch.bindUDPSocketIPv4() else { return }
            let ourCandidates = SignalingUDPPunch.gatherCandidates(on: fd, localPort: localPort)
            let answer: [String: Any] = [
                "type": "punch_answer",
                "session_id": sessionID,
                "token": tokenHex,
                "candidates": ourCandidates,
                "direct": directEndpoints,
                "ipv6": directEndpoints,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: answer),
               let text = String(data: data, encoding: .utf8) {
                try? await ws.send(.string(text))
            }
            guard !peerCandidates.isEmpty,
                  let outcome = SignalingUDPPunch.punchHole(on: fd, peerCandidates: peerCandidates,
                                                            token: token, timeoutMs: 2_200),
                  let bridge = SignalingUDPBridge(punchedFD: fd, outcome: outcome, hostQuicPort: hostPort) else {
                Darwin.close(fd)
                return
            }
            self.recordBridge(bridge)
        }
    }

    private func recordBridge(_ bridge: SignalingUDPBridge) {
        var evicted: [SignalingUDPBridge] = []
        let shouldCloseImmediately: Bool = lock.withLock {
            if stopped { return true }
            bridges.removeAll { $0.isClosed }
            bridges.append(bridge)
            while bridges.count > 8 {
                evicted.append(bridges.removeFirst())
            }
            return false
        }
        if shouldCloseImmediately { bridge.close() }
        for old in evicted { old.close() }
    }
}

enum CloudflareClientSignaling {
    // The offer round trip includes the host gathering its own candidates.
    // Preserve a wider retry window if there is no advertised alternative.
    static func punchTimeoutMs(offerMs: Int, hasDirect: Bool) -> Int {
        let estimate = min(1_000, max(0, offerMs)) * 2 + 300
        return min(2_200, max(hasDirect ? 750 : 1_800, estimate))
    }

    fileprivate static func parseDirectEndpoints(from json: [String: Any]) -> [String] {
        let raw = ((json["direct"] as? [String]) ?? []) + ((json["ipv6"] as? [String]) ?? [])
        var out: [String] = []
        for item in raw {
            if let ep = NetworkAddresses.numericEndpoint(item), !out.contains(ep) {
                out.append(ep)
            }
        }
        return out
    }

    static func checkPresence(config: CloudflareSignalingConfiguration,
                              hostID: String) async -> CloudflareHostPresence? {
        guard let normalizedHost = NetworkAddresses.deviceID(hostID),
              let url = config.httpURL(path: "/v1/presence/\(normalizedHost)") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2.0
        if let token = config.token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["online"] as? Bool == true else { return nil }
        let name = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let directEndpoints = parseDirectEndpoints(from: json)
        return CloudflareHostPresence(hostID: normalizedHost, name: name, directEndpoints: directEndpoints)
    }

    static func discoverOnlineHosts(config: CloudflareSignalingConfiguration,
                                    identity: SignalingIdentity,
                                    fallbackHostIDs: [String],
                                    ownDeviceID: String?) async -> [String: CloudflareHostPresence] {
        let normalizedOwn = ownDeviceID.flatMap(NetworkAddresses.deviceID)
        if let url = config.httpURL(path: "/v1/hosts"),
           var request = identity.signedRequest(url: url, role: "client", hostID: "directory",
                                                token: config.token) {
            request.timeoutInterval = 2.5
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse {
                if http.statusCode == 200,
                   let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let list = json["hosts"] as? [[String: Any]] {
                    var online: [String: CloudflareHostPresence] = [:]
                    for entry in list {
                        guard entry["online"] as? Bool != false,
                              let rawID = entry["host_id"] as? String,
                              let hostID = NetworkAddresses.deviceID(rawID),
                              hostID != normalizedOwn else { continue }
                        let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let directEndpoints = parseDirectEndpoints(from: entry)
                        online[hostID] = CloudflareHostPresence(hostID: hostID, name: name,
                                                                directEndpoints: directEndpoints)
                    }
                    return online
                }
                if http.statusCode != 404 {
                    return [:]
                }
            }
        }

        // Backward-compatible fallback for older Workers without /v1/hosts
        var online: [String: CloudflareHostPresence] = [:]
        await withTaskGroup(of: CloudflareHostPresence?.self) { group in
            for hostID in fallbackHostIDs where hostID != normalizedOwn {
                group.addTask {
                    await checkPresence(config: config, hostID: hostID)
                }
            }
            for await item in group {
                if let item { online[item.hostID] = item }
            }
        }
        return online
    }

    struct NegotiationResult: Sendable {
        let bridge: SignalingUDPBridge?
        let directEndpoints: [String]
    }

    static func negotiateHolePunch(config: CloudflareSignalingConfiguration,
                                   identity: SignalingIdentity,
                                   hostID: String) async -> NegotiationResult {
        guard let normalizedHost = NetworkAddresses.deviceID(hostID),
              let wsURL = config.webSocketURL(path: "/v1/client/\(normalizedHost)"),
              let request = identity.signedRequest(url: wsURL, role: "client", hostID: normalizedHost,
                                                   token: config.token),
              let (fd, localPort) = SignalingUDPPunch.bindUDPSocketIPv4() else {
            return NegotiationResult(bridge: nil, directEndpoints: [])
        }

        return await Task.detached(priority: .userInitiated) {
            let session = URLSession(configuration: .ephemeral)
            let ws = session.webSocketTask(with: request)
            ws.resume()
            defer {
                ws.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
            }

            let ourCandidates = SignalingUDPPunch.gatherCandidates(on: fd, localPort: localPort)
            let offer: [String: Any] = [
                "type": "offer",
                "candidates": ourCandidates,
            ]
            guard let offerData = try? JSONSerialization.data(withJSONObject: offer),
                  let offerText = String(data: offerData, encoding: .utf8) else {
                Darwin.close(fd)
                return NegotiationResult(bridge: nil, directEndpoints: [])
            }

            let offerStart = DispatchTime.now().uptimeNanoseconds
            let negotiated: (token: Data?, hostCandidates: [String], direct: [String]) = await withTaskGroup(
                of: (Data?, [String], [String])?.self
            ) { group in
                group.addTask {
                    do {
                        try await ws.send(.string(offerText))
                        var knownDirect: [String] = []
                        while !Task.isCancelled {
                            let msg = try await ws.receive()
                            let text: String
                            switch msg {
                            case .string(let s): text = s
                            case .data(let d): text = String(decoding: d, as: UTF8.self)
                            @unknown default: continue
                            }
                            guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                                  let type = json["type"] as? String else { continue }
                            if type == "offer_ack" {
                                knownDirect = parseDirectEndpoints(from: json)
                            } else if type == "punch_answer" {
                                let direct = parseDirectEndpoints(from: json)
                                let mergedDirect = direct.isEmpty ? knownDirect : direct
                                let token = (json["token"] as? String).flatMap(SignalingUDPPunch.decodeHexToken)
                                let peers = (json["candidates"] as? [String]) ?? []
                                return (token, peers, mergedDirect)
                            } else if type == "error" {
                                return (nil, [], knownDirect)
                            }
                        }
                    } catch {}
                    return nil
                }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(2_200))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first ?? (nil, [], [])
            }

            ws.cancel(with: .normalClosure, reason: nil)

            let timeout = punchTimeoutMs(offerMs: Int((DispatchTime.now().uptimeNanoseconds - offerStart) / 1_000_000),
                                         hasDirect: !negotiated.direct.isEmpty)
            guard let token = negotiated.token, !negotiated.hostCandidates.isEmpty,
                  let outcome = SignalingUDPPunch.punchHole(on: fd, peerCandidates: negotiated.hostCandidates,
                                                            token: token, timeoutMs: timeout),
                  let bridge = SignalingUDPBridge(punchedFD: fd, outcome: outcome, hostQuicPort: nil) else {
                Darwin.close(fd)
                return NegotiationResult(bridge: nil, directEndpoints: negotiated.direct)
            }
            return NegotiationResult(bridge: bridge, directEndpoints: negotiated.direct)
        }.value
    }
}
