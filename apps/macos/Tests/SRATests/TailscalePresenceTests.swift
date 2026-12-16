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

    func testPresenceReplacesChangedPortOnlyForPairedHost() {
        var endpoints = PairedTailscaleAddresses([hostID: "100.64.0.2:42001"])
        let hosts = [TailscaleDiscoveredHost(id: hostID, name: "Paired", endpoint: "100.64.0.2:42002"),
                     TailscaleDiscoveredHost(id: ownID, name: "Unpaired", endpoint: "100.64.0.3:42002")]
        XCTAssertEqual(endpoints.recordPresence(hosts, trusted: [hostID]), [hostID])
        XCTAssertEqual(endpoints.endpoints, [hostID: "100.64.0.2:42002"])
        XCTAssertTrue(endpoints.recordPresence(hosts, trusted: [hostID]).isEmpty)
        XCTAssertTrue(endpoints.recordPresence([], trusted: [hostID]).isEmpty)
    }
}
