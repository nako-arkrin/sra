import AppKit
import XCTest
@testable import SRA

final class DiagnosticBufferTests: XCTestCase {
    func testVideoSendStatsReportOnlyNumericFields() throws {
        let json = #"{"duration_ms":5100,"frames":210,"bytes":3000000,"largest_frame":120000,"peak_write_us":84000,"peak_queue_us":44000,"sent_packets":2750,"lost_packets":3,"bitrate_percent":80,"target_fps":48,"quality_reports":9,"peak_client_p90_us":34000,"paced_frames":112,"datagram_frames":203,"video_shards":3200,"parity_shards":640,"video_fallbacks":2,"fec_percent":25,"expired_frames":4,"interactive":true,"extra":"private"}"#
        let stats = try XCTUnwrap(VideoSendStats.decode(Data(json.utf8)))
        let line = DiagnosticBuffer().append(.host, .videoSend, send: stats)
        XCTAssertTrue(line.contains("peak_write_us=84000 peak_queue_us=44000"))
        XCTAssertTrue(line.contains("sent_packets=2750 lost_packets=3 bitrate_percent=80"))
        XCTAssertTrue(line.contains("target_fps=48 quality_reports=9 interactive=1"))
        XCTAssertTrue(line.contains("peak_client_p90_us=34000 paced_frames=112"))
        XCTAssertTrue(line.contains("datagram_frames=203 video_shards=3200 parity_shards=640"))
        XCTAssertTrue(line.contains("video_fallbacks=2 fec_percent=25 expired_frames=4"))
        XCTAssertFalse(line.contains("private"))
    }

    func testVideoCatchUpAlwaysPresentsTheNewestFrame() {
        XCTAssertFalse(ProxyChannel.shouldCatchUp(queuedUs: 63_519, hasNewer: false))
        XCTAssertTrue(ProxyChannel.shouldCatchUp(queuedUs: 20_000, hasNewer: true))
        XCTAssertFalse(ProxyChannel.shouldCatchUp(queuedUs: 9_000, hasNewer: true))
    }

    func testFlowSeparatesNetworkArrivalFromClientBacklogAndIgnoresIdle() throws {
        var meter = VideoFlowMeter()
        XCTAssertNil(meter.sample(arrival: 0, now: 0, submitted: true, latency: nil))
        let latency = StageLatency(captureUs: 900, encodeUs: 5_000, rttUs: 35_000, decodeUs: nil, sendQueueUs: 150)
        var report: FrameFlow?
        for i in 0...50 {
            let time = UInt64(10_000_000_000 + i * 100_000_000)
            report = meter.sample(arrival: time, now: time + (i == 7 ? 60_000_000 : 0),
                                  submitted: i != 7, latency: i == 7 ? latency : nil, rendererUs: i == 7 ? 12_345 : 0)
        }
        var flow = try XCTUnwrap(report)
        flow.desktop = true
        flow.displayFPS = 48
        flow.rendererDrops = 2
        XCTAssertEqual(flow.received, 51)
        XCTAssertEqual(flow.submitted, 50)
        XCTAssertEqual(flow.maxArrivalMs, 100)
        XCTAssertEqual(flow.maxGapMs, 200)
        let buffer = DiagnosticBuffer()
        buffer.append(.client, .videoFlow, window: 987654321, flow: flow)
        let text = buffer.report(role: .client)
        XCTAssertTrue(text.contains("mode=desktop display_fps=48 renderer_drops=2 peak_renderer_us=12345"))
        XCTAssertTrue(text.contains("peak_client_queue_us=60000"))
        XCTAssertTrue(text.contains("peak_rtt_us=35000"))
        XCTAssertFalse(text.contains("987654321"))
    }

    func testNewestEventsRemainInOrderWhenBufferWraps() {
        let buffer = DiagnosticBuffer(capacity: 3)
        buffer.append(.client, .connectAttempt)
        buffer.append(.client, .connected)
        buffer.append(.client, .windowCreate, window: 987654321)
        buffer.append(.client, .firstFrameDecoded, window: 987654321)

        let events = buffer.report(role: .client).split(separator: "\n").suffix(3)
        XCTAssertEqual(events.map { $0.split(separator: " ", maxSplits: 1)[1] }, [
            "client connected", "client window_create window=#1", "client first_frame_decoded window=#1",
        ])
    }

    func testUntrustedReasonIsNeverCopiedVerbatim() {
        let buffer = DiagnosticBuffer()
        let privateValues = ["192.0.2.25:5900", "Taxes — confidential", "internal.example.net", "device-id 123456"]
        for raw in privateValues {
            buffer.append(.client, .connectionError, .init(sanitizing: raw))
        }
        buffer.append(.host, .inputRejected, .init(sanitizing: "no_ax_window"))
        let report = buffer.report(role: .both)
        for raw in privateValues { XCTAssertFalse(report.contains(raw)) }
        XCTAssertTrue(report.contains("connection_error result=unknown"))
        XCTAssertTrue(report.contains("input_rejected result=no_ax_window"))
    }

    @MainActor
    func testHostConnectionFailureReportsPhaseAndReason() {
        let buffer = DiagnosticBuffer()
        buffer.append(.host, .hostConnectionError, .busy, phase: .admission)
        XCTAssertTrue(buffer.report(role: .host).contains("host host_connection_error result=busy phase=admission"))
    }

    @MainActor
    func testCopyButtonWritesPlainTextForEveryRole() {
        let buffer = DiagnosticBuffer()
        buffer.append(.host, .hostStarted)
        for (role, name) in [(DeviceRole.host, "host"), (.client, "client"), (.both, "host+client")] {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            CopyDiagnosticsButton(role: role).copy(to: pasteboard, buffer: buffer)
            XCTAssertTrue(pasteboard.types?.contains(.string) == true)
            XCTAssertTrue(pasteboard.types?.allSatisfy { $0 == .string || $0.rawValue == "NSStringPboardType" } == true)
            let report = pasteboard.string(forType: .string) ?? ""
            XCTAssertTrue(report.hasPrefix("SRA Diagnostics\nVersion: "))
            XCTAssertTrue(report.contains("\nCommit: "))
            XCTAssertTrue(report.contains("\nmacOS: "))
            XCTAssertTrue(report.contains("\nRole: \(name)\n"))
            XCTAssertNotNil(report.range(of: #"\n\+[0-9]+ms host host_started$"#, options: .regularExpression))
        }
    }

    func testCalVerParsingAndDiagnosticsFormatting() throws {
        XCTAssertEqual(SRAVersion.parse("v26.1225.1"), SRAVersion(yy: 26, month: 12, day: 25, release: 1))
        XCTAssertEqual(SRAVersion.parse("26.1225.2")?.tagVersion, "v26.1225.2")
        XCTAssertEqual(SRAVersion.parse("v27.0105.1")?.plistVersion, "27.0105.1")
        XCTAssertEqual(SRAVersion.parse("28.0229.3")?.tagVersion, "v28.0229.3")

        for invalid in ["0.4.8", "v26.125.1", "26.1301.1", "26.0229.1", "26.1225.0", "26.1225.01", "2026.1225.1"] {
            XCTAssertNil(SRAVersion.parse(invalid), "Expected invalid CalVer: \(invalid)")
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SRAVersionTest-\(UUID().uuidString).bundle")
        let contents = dir.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plist: [String: Any] = [
            "CFBundleIdentifier": "io.github.nako-arkrin.sra.version-test",
            "CFBundleShortVersionString": "26.1227.1",
            "CFBundleVersion": "26.1227.1",
            "SRASourceCommit": String(repeating: "a", count: 40),
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: dir))

        XCTAssertEqual(SRAVersion.displayVersion(bundle: bundle), "v26.1227.1")
        let report = DiagnosticBuffer().report(role: .client, bundle: bundle)
        XCTAssertTrue(report.contains("Version: v26.1227.1\nCommit: \(String(repeating: "a", count: 40))"))
        XCTAssertFalse(report.contains("(build "))
    }
}
