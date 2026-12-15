import AppKit
import XCTest
@testable import SRA

final class StageLatencyTests: XCTestCase {
    private func decode(_ json: String) throws -> StageLatency {
        try JSONDecoder().decode(StageLatency.self, from: Data(json.utf8))
    }

    func testDecodesAndFormatsAllStages() throws {
        let latency = try decode(#"{"window":7,"capture_us":4200,"encode_us":3100,"rtt_us":12000,"decode_us":1800}"#)
        XCTAssertEqual(latency.milliseconds(.capture), 4.2)
        XCTAssertEqual(latency.milliseconds(.encode), 3.1)
        XCTAssertEqual(latency.milliseconds(.rtt), 12)
        XCTAssertEqual(latency.milliseconds(.decode), 1.8)
        XCTAssertEqual(latency.summary.replacingOccurrences(of: ",", with: "."),
                       "Capture 4.2 ms · Encode 3.1 ms · RTT 12.0 ms · Decode 1.8 ms")
    }

    func testMissingHostFieldsAreNotTreatedAsZero() throws {
        let latency = try decode(#"{"capture_us":null,"rtt_us":1000,"decode_us":0}"#)
        XCTAssertNil(latency.captureUs)
        XCTAssertNil(latency.encodeUs)
        XCTAssertEqual(latency.label(.capture), "Capture —")
        XCTAssertEqual(latency.label(.encode), "Encode —")
        XCTAssertEqual(latency.bottleneck, .rtt)
    }

    func testInvalidTimingPayloadsAreRejected() {
        XCTAssertThrowsError(try decode(#"{"rtt_us":1000}"#))
        XCTAssertThrowsError(try decode(#"{"capture_us":-1,"rtt_us":1000,"decode_us":2000}"#))
    }

    func testHighlightsOnlyTheUniqueSlowestStage() {
        for stage in StageLatency.Stage.allCases {
            let latency = StageLatency(captureUs: stage == .capture ? 30_000 : 1_000,
                                       encodeUs: stage == .encode ? 30_000 : 1_000,
                                       rttUs: stage == .rtt ? 30_000 : 1_000,
                                       decodeUs: stage == .decode ? 30_000 : 1_000)
            XCTAssertEqual(latency.bottleneck, stage)
        }
        XCTAssertNil(StageLatency(captureUs: 2000, encodeUs: nil, rttUs: 2000, decodeUs: 0).bottleneck)
        XCTAssertNil(StageLatency(captureUs: nil, encodeUs: nil, rttUs: 0, decodeUs: 0).bottleneck)
    }

    @MainActor
    func testWindowUpdatesLatencyWithoutInterceptingInput() throws {
        let latency = StageLatency(captureUs: nil, encodeUs: 4500, rttUs: 2000, decodeUs: 1000)
        let surface = RemoteSurface(window: .init(value: 7), app: nil, title: "Editor", bounds: nil)
        let remote = RemoteWindow(surface: surface, deliver: { _ in })
        defer { remote.close() }
        let canvas = try XCTUnwrap(remote.window?.contentView as? RemoteCanvas)
        XCTAssertNil(remote.stageLatency)
        remote.updateLatency(latency)
        XCTAssertEqual(remote.stageLatency, latency)
        canvas.layoutSubtreeIfNeeded()
        let hud = try XCTUnwrap(canvas.subviews.first { $0 is NSVisualEffectView })
        XCTAssertFalse(hud.isHidden)
        XCTAssertGreaterThan(hud.frame.width, 0)
        XCTAssertNil(hud.hitTest(NSPoint(x: hud.frame.midX, y: hud.frame.midY)))
        XCTAssertTrue(remote.window?.firstResponder === canvas)
        remote.updateLatency(nil)
        XCTAssertTrue(hud.isHidden)
    }
}
