import XCTest
@testable import SRA

final class VideoQualityTests: XCTestCase {
    func testQueuePercentileSkipsAndRendererPressure() throws {
        var meter = VideoQualityMeter()
        for i in 0..<10 {
            let now: UInt64 = 1_000_000_000 + UInt64(i) * 56_000_000
            let sample = meter.sample(arrival: now - UInt64(i + 1) * 1_000_000, now: now,
                                      deadline: i < 3 ? now - 25_000_000 : now + 2_000_000,
                                      presented: i >= 2, rendererBusy: i == 1)
            if i < 9 { XCTAssertNil(sample); continue }
            let q = try XCTUnwrap(sample)
            XCTAssertEqual(q, VideoQualityReport(durationMs: 504, received: 10, submitted: 8,
                                                 late: 3, backlogged: 1, queueP90Us: 9000))
            let command = q.command(window: 7)
            XCTAssertTrue(JSONSerialization.isValidJSONObject(command))
            XCTAssertEqual(command["command"] as? String, "video_quality")
        }
    }

    func testIdleAndSparseWindowsDoNotThrottlePlayback() {
        var meter = VideoQualityMeter()
        for now: UInt64 in [100, 600_000_000, 4_000_000_000, 5_000_000_000] {
            XCTAssertNil(meter.sample(arrival: now, now: now, deadline: now, presented: true, rendererBusy: false))
        }
    }

    func testInteractionIsWindowLocalAndEasesBackToAudio() {
        let clock = MediaClock()
        let start: UInt64 = 2_000_000_000
        clock.interact(window: 1, at: start)
        for ms: UInt64 in [0, 100, 350, 650, 950, 1000] {
            let now = start + ms * 1_000_000
            let pts = 1_000_000 + ms * 1_000
            let audio = clock.deadline(pts: pts, arrivalNs: now)
            let active = clock.deadline(pts: pts, arrivalNs: now, video: 1)
            let other = clock.deadline(pts: pts, arrivalNs: now, video: 2)
            XCTAssertEqual(audio, other)
            if ms <= 350 { XCTAssertEqual(active - now, 4_000_000) }
            if ms == 650 {
                XCTAssertGreaterThan(active - now, 4_000_000)
                XCTAssertLessThan(active, audio)
            }
            if ms >= 950 { XCTAssertEqual(active, audio) }
        }
    }

    func testNoTimestampReversalAndNoModeLeakOnReconnect() {
        let clock = MediaClock()
        let first = clock.deadline(pts: 100_000, arrivalNs: 1_000_000_000, video: 2)
        clock.interact(window: 2, at: 1_001_000_000)
        let next = clock.deadline(pts: 101_000, arrivalNs: 1_002_000_000, video: 2)
        XCTAssertGreaterThan(next, first)
        clock.reset()
        let reset = clock.deadline(pts: 110_000, arrivalNs: 1_010_000_000, video: 2)
        XCTAssertEqual(reset, MediaClock().deadline(pts: 110_000, arrivalNs: 1_010_000_000, video: 2))
    }
}
