import XCTest
@testable import SRA

final class TailscalePresenceTests: XCTestCase {
    private let ownID = String(repeating: "a", count: 64)
    private let hostID = String(repeating: "b", count: 64)
    private let loopback = "127.0.0.1"

    func testStatusSelectsOnlyExplicitOnlinePeerIPv4s() {
        let status = Data("""
        {
          "Self": {"ID":"self","Online":true,"TailscaleIPs":["100.64.0.1"]},
          "Peer": {
            "one":{"ID":"peer","Online":true,"TailscaleIPs":["100.64.0.2","100.64.0.1","100.127.255.255",
              "100.64.0.2","100.128.0.1","192.168.0.2","fd7a:115c:a1e0::1","100.64.0.256"]},
            "two":{"Online":false,"TailscaleIPs":["100.64.0.3"]},
            "three":{"TailscaleIPs":["100.64.0.4"]},
            "four":{"ID":"self","Online":true,"TailscaleIPs":["100.64.0.5"]}
          }
        }
        """.utf8)
        XCTAssertEqual(Tailscale.onlinePeerIPv4s(from: status), ["100.127.255.255", "100.64.0.2"])
        XCTAssertTrue(Tailscale.onlinePeerIPv4s(from: Data(#"{"Peer":{}}"#.utf8)).isEmpty)
        XCTAssertTrue(Tailscale.onlinePeerIPv4s(from: Data("invalid".utf8)).isEmpty)
    }

    func testCLIForcesCommandLineModeAndFallsBackOnNonJSONOutput() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func executable(_ name: String, body: String) throws -> String {
            let file = directory.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body).write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file.path
        }
        let invalid = try executable("invalid", body: "echo not-json")
        let cli = try executable("cli", body: """
        [ "$TAILSCALE_BE_CLI" = 1 ] && [ "$1 $2" = "status --json" ] || exit 1
        echo '{"Peer":{"host":{"Online":true,"TailscaleIPs":["100.64.0.3"]}}}'
        """)
        // Cold launches of freshly written scripts can exceed the production discovery budget.
        // Test command-line behavior independently of machine load.
        XCTAssertEqual(Tailscale.onlinePeerIPv4s(executables: [invalid, cli], timeoutMs: 4_000), ["100.64.0.3"])
        XCTAssertTrue(Tailscale.onlinePeerIPv4s(executables: [invalid], timeoutMs: 4_000).isEmpty)
    }

    func testLoopbackPresenceAndReleaseOfOccupiedPort() async throws {
        var responder: TailscalePresenceResponder? = try XCTUnwrap(
            TailscalePresenceResponder(localIP: loopback, presencePort: 0, id: hostID, name: "实验主机", quicPort: 42001))
        let port = try XCTUnwrap(responder?.port)
        let client = TailscalePresenceClient(peerIPv4s: { ["127.0.0.1", "127.0.0.1", "192.168.0.2"] }, port: port)
        let results = await client.discover(localIP: loopback, ownID: ownID)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.id, hostID)
        XCTAssertEqual(results.first?.name, "实验主机")
        XCTAssertEqual(results.first?.endpoint, "127.0.0.1:42001")
        XCTAssertNil(TailscalePresenceResponder(localIP: loopback, presencePort: port, id: hostID, name: "Other",
                                               quicPort: 42001))
        responder = nil
        let offline = await client.discover(localIP: loopback, ownID: ownID)
        XCTAssertTrue(offline.isEmpty)
        XCTAssertNotNil(TailscalePresenceResponder(localIP: loopback, presencePort: port, id: hostID, name: "Restart",
                                                   quicPort: 42002))
        XCTAssertNil(TailscalePresenceResponder(localIP: "0.0.0.0", presencePort: 0, id: hostID, name: "Wildcard",
                                               quicPort: 42001))
    }

    func testLoopbackRejectsInvalidAndSelfAdvertisements() async throws {
        await withTaskGroup(of: Bool.self) { group in
            for (id, name, port) in [(ownID, "Self", UInt16(1)), ("bad", "Bad ID", 1),
                                     (hostID, "  ", 1), (hostID, "Zero port", 0)] {
                let localIP = loopback
                let ownID = ownID
                group.addTask {
                    guard let responder = TailscalePresenceResponder(localIP: localIP, presencePort: 0,
                        id: id, name: name, quicPort: port) else { return false }
                    let client = TailscalePresenceClient(peerIPv4s: { [localIP] }, port: responder.port)
                    let hosts = await client.discover(localIP: localIP, ownID: ownID)
                    return withExtendedLifetime(responder) { hosts.isEmpty }
                }
            }
            for await rejected in group { XCTAssertTrue(rejected) }
        }
    }

    func testPresenceAddsCandidateWithoutReplacingSavedPortUntilAuthenticated() throws {
        var endpoints = PairedTailscaleAddresses([hostID: "100.64.0.2:42001"])
        let discovery = TailscaleDiscoveredHost(id: hostID, name: "Paired", endpoint: "100.64.0.2:42002")
        let candidates = endpoints.candidates(for: hostID, discovery: discovery, trusted: true)
        let routes = NetworkAddresses(lan: nil, direct: [], tailscale: candidates.saved, discoveredTailscale: candidates.discovered)
        let data = Data(try XCTUnwrap(routes.json).utf8)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(wire["tailscale"] as? String, "100.64.0.2:42001")
        XCTAssertEqual(wire["discovered_tailscale"] as? String, "100.64.0.2:42002")
        XCTAssertEqual(endpoints.endpoints, [hostID: "100.64.0.2:42001"])
        XCTAssertNil(endpoints.candidates(for: hostID, discovery: nil, trusted: true).discovered)
        XCTAssertNil(endpoints.candidates(for: hostID, discovery: discovery, trusted: false).saved)
        endpoints.record(discovery.endpoint, for: hostID, trusted: false)
        XCTAssertEqual(endpoints.endpoints, [hostID: "100.64.0.2:42001"])
        endpoints.record(discovery.endpoint, for: hostID, trusted: true)
        XCTAssertEqual(endpoints.endpoints, [hostID: "100.64.0.2:42002"])
    }

    func testSharingSynchronizesWhenTailscaleArrivesChangesAndDisconnects() async throws {
        var sharing = TailscalePresenceSharing()
        var boundIPs: [String] = []
        var presencePort: UInt16?
        let bind: (String, UInt16) -> TailscalePresenceResponder? = { ip, quicPort in
            boundIPs.append(ip)
            let responder = TailscalePresenceResponder(localIP: self.loopback, presencePort: presencePort ?? 0,
                                                       id: self.hostID, name: "Host", quicPort: quicPort)
            presencePort = responder?.port
            return responder
        }
        sharing.sync(localIP: nil, hostPort: 42001, start: bind)
        XCTAssertTrue(boundIPs.isEmpty)
        sharing.sync(localIP: "100.64.0.2", hostPort: 42001, start: bind)
        sharing.sync(localIP: "100.64.0.2", hostPort: 42001, start: bind)
        XCTAssertEqual(boundIPs, ["100.64.0.2"])
        let client = TailscalePresenceClient(peerIPv4s: { ["127.0.0.1"] }, port: try XCTUnwrap(presencePort))
        let first = await client.discover(localIP: loopback, ownID: ownID)
        XCTAssertEqual(first.first?.endpoint, "127.0.0.1:42001")
        sharing.sync(localIP: "100.64.0.3", hostPort: 42002, start: bind)
        XCTAssertEqual(boundIPs, ["100.64.0.2", "100.64.0.3"])
        let changed = await client.discover(localIP: loopback, ownID: ownID)
        XCTAssertEqual(changed.first?.endpoint, "127.0.0.1:42002")
        sharing.sync(localIP: nil, hostPort: 42002, start: bind)
        let disconnected = await client.discover(localIP: loopback, ownID: ownID)
        XCTAssertTrue(disconnected.isEmpty)
        sharing.sync(localIP: "100.64.0.3", hostPort: nil, start: bind)
        XCTAssertEqual(boundIPs.count, 2)
    }

    func testParsePingOutputRecognizesDirectAndDERP() {
        let upgraded = """
        pong from host (100.64.0.2) via DERP(hkg) in 48.6ms
        pong from host (100.64.0.2) via 203.0.113.5:41641 in 12.4ms
        """
        XCTAssertEqual(Tailscale.parsePingOutput(upgraded), .direct(endpoint: "203.0.113.5:41641", rttMs: 12))
        XCTAssertEqual(
            Tailscale.parsePingOutput("pong from host (100.64.0.2) via DERP(tok) in 1.2s\n"),
            .relay(region: "tok", rttMs: 1200))
        XCTAssertEqual(
            Tailscale.parsePingOutput("pong from host (100.64.0.2) via [::1]:41641 in 450µs\n"),
            .direct(endpoint: "[::1]:41641", rttMs: 0))
        XCTAssertEqual(Tailscale.parsePingOutput("timed out waiting for pong\n"), .unknown)
    }
}
