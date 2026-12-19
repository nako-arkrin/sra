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
        XCTAssertEqual(latency.summary().replacingOccurrences(of: ",", with: "."),
                       "Frame Read 4.2 ms · Encode 3.1 ms · Network RTT 12.0 ms · Decode 1.8 ms")
    }

    func testSimplifiedChineseLabels() throws {
        let appDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = try XCTUnwrap(Bundle(url: appDirectory.appendingPathComponent("Resources/zh-Hans.lproj")))
        let latency = StageLatency(captureUs: 4200, encodeUs: 6800, rttUs: 18500, decodeUs: 2100)
        XCTAssertEqual(latency.summary(in: bundle).replacingOccurrences(of: ",", with: "."),
                       "取帧 4.2 毫秒 · 编码 6.8 毫秒 · 网络往返 18.5 毫秒 · 解码 2.1 毫秒")
        XCTAssertEqual(bundle.localizedString(forKey: "Show Window Latency Overlay", value: nil, table: nil),
                       "显示窗口延迟浮层")
    }

    func testMissingHostFieldsAreNotTreatedAsZero() throws {
        let latency = try decode(#"{"capture_us":null,"rtt_us":1000,"decode_us":0}"#)
        XCTAssertNil(latency.captureUs)
        XCTAssertNil(latency.encodeUs)
        XCTAssertEqual(latency.label(.capture), "Frame Read —")
        XCTAssertEqual(latency.label(.encode), "Encode —")
        XCTAssertNil(latency.slowestProcessingStage)
    }

    func testPassthroughDoesNotClaimZeroDecodeTime() throws {
        var latency = try decode(#"{"rtt_us":4000,"decode_us":null,"send_queue_us":8500}"#)
        latency.clientQueueUs = 1500
        XCTAssertEqual(latency.label(.decode), "Decode —")
        XCTAssertEqual(latency.milliseconds(.sendQueue), 8.5)
        XCTAssertEqual(latency.milliseconds(.clientQueue), 1.5)
        let roundTrip = try JSONDecoder().decode(StageLatency.self, from: JSONEncoder().encode(latency))
        XCTAssertEqual(roundTrip, latency)
    }

    func testInvalidTimingPayloadsAreRejected() {
        XCTAssertThrowsError(try decode(#"{"decode_us":1000}"#))
        XCTAssertThrowsError(try decode(#"{"capture_us":-1,"rtt_us":1000,"decode_us":2000}"#))
    }

    func testSlowestProcessingStageDoesNotCompareRTT() {
        for stage in [StageLatency.Stage.capture, .encode, .decode] {
            let latency = StageLatency(captureUs: stage == .capture ? 30_000 : 1_000,
                                       encodeUs: stage == .encode ? 30_000 : 1_000,
                                       rttUs: 250_000,
                                       decodeUs: stage == .decode ? 30_000 : 1_000)
            XCTAssertEqual(latency.slowestProcessingStage, stage)
        }
        XCTAssertNil(StageLatency(captureUs: 2000, encodeUs: nil, rttUs: 250_000, decodeUs: 2000).slowestProcessingStage)
        XCTAssertNil(StageLatency(captureUs: nil, encodeUs: nil, rttUs: 250_000, decodeUs: 0).slowestProcessingStage)
    }

    func testThrottleDeliversFirstAndLimitsSubsequentUpdates() {
        let now = ContinuousClock.now
        var throttle = LatencyThrottle()
        XCTAssertTrue(throttle.allowsUpdate(at: now))
        XCTAssertFalse(throttle.allowsUpdate(at: now + .milliseconds(100)))
        XCTAssertFalse(throttle.allowsUpdate(at: now + .milliseconds(249)))
        XCTAssertTrue(throttle.allowsUpdate(at: now + .milliseconds(250)))
        XCTAssertFalse(throttle.allowsUpdate(at: now + .milliseconds(251)))
        XCTAssertTrue(throttle.allowsUpdate(at: now + .milliseconds(500)))
    }

    @MainActor
    func testWindowUpdatesLatencyWithoutInterceptingInput() throws {
        let latency = StageLatency(captureUs: nil, encodeUs: 4500, rttUs: 2000, decodeUs: 1000)
        let surface = RemoteSurface(window: .init(value: 7), app: nil, title: "Editor", bounds: nil)
        let remote = RemoteWindow(surface: surface, deliver: { _ in })
        defer { remote.close() }
        let canvas = try XCTUnwrap(remote.window?.contentView as? RemoteCanvas)
        let core = CoreSession(profile: "latency-test", name: "Test", defaults: .standard)
        XCTAssertFalse(core.showLatencyOverlay)
        XCTAssertNil(remote.stageLatency)
        remote.updateLatency(latency)
        XCTAssertEqual(remote.stageLatency, latency)
        XCTAssertFalse(canvas.subviews.contains { $0 is StageLatencyHUD })
        remote.setLatencyOverlayVisible(true)
        canvas.layoutSubtreeIfNeeded()
        let hud = try XCTUnwrap(canvas.subviews.first { $0 is StageLatencyHUD })
        XCTAssertFalse(hud.isHidden)
        XCTAssertGreaterThan(hud.frame.width, 0)
        XCTAssertNil(hud.hitTest(NSPoint(x: hud.frame.midX, y: hud.frame.midY)))
        XCTAssertTrue(remote.window?.firstResponder === canvas)
        remote.setLatencyOverlayVisible(false)
        XCTAssertTrue(hud.isHidden)
        remote.setLatencyOverlayVisible(true)
        XCTAssertFalse(hud.isHidden)
        remote.updateLatency(nil)
        XCTAssertTrue(hud.isHidden)
    }
}
