import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import SRA

final class CloudflareSignalingTests: XCTestCase {
    func testPunchTimeoutProtectsOnlyRouteAndCapsSlowNegotiations() {
        XCTAssertEqual(CloudflareClientSignaling.punchTimeoutMs(offerMs: 40, hasDirect: true), 750)
        XCTAssertEqual(CloudflareClientSignaling.punchTimeoutMs(offerMs: 40, hasDirect: false), 1_800)
        XCTAssertEqual(CloudflareClientSignaling.punchTimeoutMs(offerMs: 500, hasDirect: true), 1_300)
        XCTAssertEqual(CloudflareClientSignaling.punchTimeoutMs(offerMs: 2_000, hasDirect: false), 2_200)
    }

    func testConfigurationNormalizesHTTPSAndLoopbackHTTPAndRejectsInsecureURLs() {
        let https = CloudflareSignalingConfiguration(urlString: "  https://signal.example.com///  ", token: " secret-token ")
        XCTAssertNotNil(https)
        XCTAssertEqual(https?.urlString, "https://signal.example.com")
        XCTAssertEqual(https?.token, "secret-token")
        XCTAssertEqual(https?.httpURL(path: "/v1/presence/abc")?.absoluteString, "https://signal.example.com/v1/presence/abc")
        XCTAssertEqual(https?.webSocketURL(path: "/v1/host/abc")?.absoluteString, "wss://signal.example.com/v1/host/abc")

        let local = CloudflareSignalingConfiguration(urlString: "http://localhost:8787/", token: "   ")
        XCTAssertNotNil(local)
        XCTAssertNil(local?.token)
        XCTAssertEqual(local?.webSocketURL(path: "/v1/host/abc")?.absoluteString, "ws://localhost:8787/v1/host/abc")

        XCTAssertNil(CloudflareSignalingConfiguration(urlString: "http://signal.example.com"))
        XCTAssertNil(CloudflareSignalingConfiguration(urlString: "wss://signal.example.com"))
        XCTAssertNil(CloudflareSignalingConfiguration(urlString: "https://signal.example.com?foo=1"))
        XCTAssertNil(CloudflareSignalingConfiguration(urlString: ""))
    }

    func testSignalingIdentityDerivesDeviceIDAndValidEd25519Signature() throws {
        let seed = Data((0..<32).map { UInt8($0 + 7) })
        let identity = try XCTUnwrap(SignalingIdentity(seed: seed))
        let expectedKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let expectedDeviceID = SHA256.hash(data: expectedKey.publicKey.rawRepresentation)
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(identity.deviceID, expectedDeviceID)
        XCTAssertEqual(identity.pubkeyHex.count, 64)

        let hostID = String(repeating: "a", count: 64)
        let url = try XCTUnwrap(URL(string: "https://signal.example.com/v1/client/\(hostID)"))
        let req = try XCTUnwrap(identity.signedRequest(url: url, role: "client", hostID: hostID,
                                                       token: "tok123", nowMs: 1_776_000_000_000))
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer tok123")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-SRA-Pubkey"), identity.pubkeyHex)
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-SRA-Timestamp"), "1776000000000")

        let sigHex = try XCTUnwrap(req.value(forHTTPHeaderField: "X-SRA-Signature"))
        var sigBytes = Data()
        var idx = sigHex.startIndex
        while idx < sigHex.endIndex {
            let next = sigHex.index(idx, offsetBy: 2)
            sigBytes.append(try XCTUnwrap(UInt8(sigHex[idx..<next], radix: 16)))
            idx = next
        }
        let payload = Data("sra-signal-v1|client|\(hostID)|1776000000000".utf8)
        XCTAssertTrue(expectedKey.publicKey.isValidSignature(sigBytes, for: payload))
    }

    func testSTUNMappedEndpointDecodesXorMappedIPv4AndPort() {
        let port: UInt16 = 54321
        let xorPort = port ^ 0x2112
        let response: [UInt8] = [
            0x01, 0x01, 0x00, 0x0c,
            0x21, 0x12, 0xa4, 0x42,
            1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,
            0x00, 0x20, 0x00, 0x08,
            0x00, 0x01, UInt8(xorPort >> 8), UInt8(xorPort & 0xff),
            198 ^ 0x21, 51 ^ 0x12, 100 ^ 0xa4, 77 ^ 0x42,
        ]
        XCTAssertEqual(SignalingUDPPunch.parseSTUNMappedEndpoint(response[...]), "198.51.100.77:54321")
    }

    func testDirectCandidatesCapAtFourForRustBindingsLimit() {
        let addresses = NetworkAddresses(
            lan: "192.168.1.10:4242",
            direct: ["127.0.0.1:50001", "[2001:db8::1]:4242", "203.0.113.10:4242", "198.51.100.99:4242"],
            tailscale: "100.64.0.5:4242",
            remembered: "198.51.100.20:4242"
        )
        XCTAssertEqual(addresses.direct.count, 4)
        XCTAssertEqual(addresses.direct, [
            "198.51.100.20:4242",
            "127.0.0.1:50001",
            "[2001:db8::1]:4242",
            "203.0.113.10:4242",
        ])
    }

    func testTailscaleFreeAutomaticReconnectKeepsSignaledEndpointsWhileSuppressingStaleSavedDirect() throws {
        let addresses = NetworkAddresses(
            lan: nil,
            direct: ["198.51.100.99:4242"],
            signaledDirect: ["127.0.0.1:54321", "203.0.113.42:42420", "[2001:db8::8]:42420"],
            tailscale: nil,
            allowsFallback: false
        )
        XCTAssertTrue(addresses.hasPath(relay: nil))
        XCTAssertEqual(addresses.direct, [
            "127.0.0.1:54321",
            "203.0.113.42:42420",
            "[2001:db8::8]:42420",
        ])
        let encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(addresses.json).utf8)) as? [String: Any]
        )
        XCTAssertEqual(encoded["no_relay"] as? Bool, true)
    }

    func testUPnPIGDParserValidatesLANGatewaysPublicIPsAndPPPoEServices() throws {
        XCTAssertTrue(UPnPIGDParser.isGloballyRoutableIPv4("203.0.113.42"))
        XCTAssertTrue(UPnPIGDParser.isGloballyRoutableIPv4("114.114.114.114"))
        XCTAssertFalse(UPnPIGDParser.isGloballyRoutableIPv4("192.168.1.1"))
        XCTAssertFalse(UPnPIGDParser.isGloballyRoutableIPv4("10.0.0.5"))
        XCTAssertFalse(UPnPIGDParser.isGloballyRoutableIPv4("172.20.10.1"))
        XCTAssertFalse(UPnPIGDParser.isGloballyRoutableIPv4("100.64.12.34"))
        XCTAssertFalse(UPnPIGDParser.isGloballyRoutableIPv4("127.0.0.1"))

        let validSSDP = """
        HTTP/1.1 200 OK\r
        CACHE-CONTROL: max-age=120\r
        LOCATION: http://192.168.31.1:1900/rootDesc.xml\r
        ST: urn:schemas-upnp-org:service:WANPPPConnection:1\r\n\r\n
        """
        let location = try XCTUnwrap(UPnPIGDParser.parseSSDPLocation(validSSDP))
        XCTAssertEqual(location.absoluteString, "http://192.168.31.1:1900/rootDesc.xml")

        // Reject SSRF attempts to localhost or public hosts
        XCTAssertNil(UPnPIGDParser.parseSSDPLocation("HTTP/1.1 200 OK\r\nLOCATION: http://127.0.0.1:8080/desc.xml\r\n"))
        XCTAssertNil(UPnPIGDParser.parseSSDPLocation("HTTP/1.1 200 OK\r\nLOCATION: http://203.0.113.1:1900/desc.xml\r\n"))

        let rootDesc = Data("""
        <?xml version="1.0"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
                <controlURL>/ctl/IPConn</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType>
                <controlURL>/ctl/PPPConn</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """.utf8)
        let services = UPnPIGDParser.parseIGDControlServices(xml: rootDesc, locationURL: location)
        XCTAssertEqual(services.count, 2)
        XCTAssertEqual(services[0].controlURL.absoluteString, "http://192.168.31.1:1900/ctl/IPConn")
        XCTAssertEqual(services[1].serviceType, "urn:schemas-upnp-org:service:WANPPPConnection:1")
        XCTAssertEqual(services[1].controlURL.absoluteString, "http://192.168.31.1:1900/ctl/PPPConn")

        let soapResp = Data("""
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
          <s:Body>
            <u:GetExternalIPAddressResponse xmlns:u="urn:schemas-upnp-org:service:WANPPPConnection:1">
              <NewExternalIPAddress>203.0.113.88</NewExternalIPAddress>
            </u:GetExternalIPAddressResponse>
          </s:Body>
        </s:Envelope>
        """.utf8)
        XCTAssertEqual(UPnPIGDParser.parseSOAPExternalIP(xml: soapResp), "203.0.113.88")
    }

    @MainActor
    func testShortPairingCodeFormattingAndPrefixResolution() {
        let hostA = "8f3a19c0" + String(repeating: "1", count: 56)
        let hostB = "8f3a19d9" + String(repeating: "2", count: 56)
        let ownID = "8f3a19c0" + String(repeating: "9", count: 56)

        XCTAssertEqual(NetworkAddresses.shortPairingCode(for: hostA), "8F3A-19C0")
        XCTAssertNil(NetworkAddresses.shortPairingCode(for: "not-a-device-id"))

        XCTAssertEqual(NetworkAddresses.shortPairingPrefix(" 8F3A-19C0 "), "8f3a19c0")
        XCTAssertEqual(NetworkAddresses.shortPairingPrefix("8f3a19"), "8f3a19")
        XCTAssertNil(NetworkAddresses.shortPairingPrefix("8f3a1")) // < 6 chars rejected
        XCTAssertNil(NetworkAddresses.shortPairingPrefix(hostA)) // 64 chars handled by deviceID()

        let candidates: Set<String> = [hostA, hostB, ownID]
        // Excludes ownID so 8f3a19c0 uniquely resolves to hostA
        XCTAssertEqual(
            CoreSession.matchShortPairingPrefix("8f3a19c0", in: candidates, excluding: ownID),
            .success(hostA)
        )
        // Shared 6-char prefix between hostA and hostB reports ambiguous
        XCTAssertEqual(
            CoreSession.matchShortPairingPrefix("8f3a19", in: candidates, excluding: ownID),
            .failure(.ambiguous)
        )
        XCTAssertEqual(
            CoreSession.matchShortPairingPrefix("deadbeef", in: candidates, excluding: ownID),
            .failure(.notFound)
        )
    }

    func testSimultaneousUDPHolePunchAndBidirectionalLoopbackBridge() async throws {
        let (clientPunchFD, clientPunchPort) = try XCTUnwrap(SignalingUDPPunch.bindUDPSocketIPv4(loopbackOnly: true))
        let (hostPunchFD, hostPunchPort) = try XCTUnwrap(SignalingUDPPunch.bindUDPSocketIPv4(loopbackOnly: true))
        let (mockHostQuicFD, mockHostQuicPort) = try XCTUnwrap(SignalingUDPPunch.bindUDPSocketIPv4(loopbackOnly: true))
        let (mockClientQuicFD, _) = try XCTUnwrap(SignalingUDPPunch.bindUDPSocketIPv4(loopbackOnly: true))
        defer {
            Darwin.close(mockHostQuicFD)
            Darwin.close(mockClientQuicFD)
        }

        let token = try XCTUnwrap(SignalingUDPPunch.decodeHexToken("0123456789abcdef0123456789abcdef"))
        let clientEndpoint = "127.0.0.1:\(clientPunchPort)"
        let hostEndpoint = "127.0.0.1:\(hostPunchPort)"

        async let clientTask = Task.detached {
            SignalingUDPPunch.punchHole(on: clientPunchFD, peerCandidates: [hostEndpoint], token: token, timeoutMs: 1_500)
        }.value
        async let hostTask = Task.detached {
            SignalingUDPPunch.punchHole(on: hostPunchFD, peerCandidates: [clientEndpoint], token: token, timeoutMs: 1_500)
        }.value

        let (clientOutcomeOpt, hostOutcomeOpt) = await (clientTask, hostTask)
        let clientOutcome = try XCTUnwrap(clientOutcomeOpt)
        let hostOutcome = try XCTUnwrap(hostOutcomeOpt)
        XCTAssertEqual(clientOutcome.peerEndpoint, hostEndpoint)
        XCTAssertEqual(hostOutcome.peerEndpoint, clientEndpoint)

        let clientBridge = try XCTUnwrap(SignalingUDPBridge(punchedFD: clientPunchFD, outcome: clientOutcome, hostQuicPort: nil))
        let hostBridge = try XCTUnwrap(SignalingUDPBridge(punchedFD: hostPunchFD, outcome: hostOutcome, hostQuicPort: mockHostQuicPort))
        defer {
            clientBridge.close()
            hostBridge.close()
        }

        var bridgeAddr = try XCTUnwrap(SignalingUDPPunch.parseIPv4SockAddr(clientBridge.localEndpoint))
        let pingPayload = Data("quic-client-hello-over-punched-udp".utf8)
        let sentToBridge = pingPayload.withUnsafeBytes { raw in
            withUnsafePointer(to: &bridgeAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(mockClientQuicFD, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        XCTAssertEqual(sentToBridge, pingPayload.count)

        var hostPfd = pollfd(fd: mockHostQuicFD, events: Int16(POLLIN), revents: 0)
        XCTAssertGreaterThan(Darwin.poll(&hostPfd, 1, 1_000), 0)
        var recvBuf = [UInt8](repeating: 0, count: 256)
        var hostSender = sockaddr_in()
        var hostSenderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let hostRead = recvBuf.withUnsafeMutableBytes { raw in
            withUnsafeMutablePointer(to: &hostSender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(mockHostQuicFD, raw.baseAddress, raw.count, 0, $0, &hostSenderLen)
                }
            }
        }
        XCTAssertEqual(Data(recvBuf.prefix(max(0, hostRead))), pingPayload)

        let pongPayload = Data("quic-server-hello-back-over-punched-udp".utf8)
        let sentReply = pongPayload.withUnsafeBytes { raw in
            withUnsafePointer(to: &hostSender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(mockHostQuicFD, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        XCTAssertEqual(sentReply, pongPayload.count)

        var clientPfd = pollfd(fd: mockClientQuicFD, events: Int16(POLLIN), revents: 0)
        XCTAssertGreaterThan(Darwin.poll(&clientPfd, 1, 1_000), 0)
        let clientRead = recvBuf.withUnsafeMutableBytes { raw in
            recvfrom(mockClientQuicFD, raw.baseAddress, raw.count, 0, nil, nil)
        }
        XCTAssertEqual(Data(recvBuf.prefix(max(0, clientRead))), pongPayload)
    }
}
