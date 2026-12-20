import CoreMedia
import XCTest
@testable import SRA

final class MediaClockTests: XCTestCase {
    func testCaptureTimestampsSurviveOverflowAndPartialBuffers() {
        let q = RemotePCMQueue(capacity: 2)
        q.beginSample(100_000)
        q.append(Data(count: RemotePCM.byteCount * 3 + 48))
        XCTAssertEqual(q.takeTimed().map { $0.0 }, [105_000, 110_000])
        q.beginSample(115_250)
        q.append(Data(count: RemotePCM.byteCount - 48))
        XCTAssertEqual(q.takeTimed().first?.0, 115_000)
        XCTAssertEqual(MediaCaptureTime.microseconds(.invalid, now: 1234), 1234)
        XCTAssertEqual(MediaCaptureTime.microseconds(CMTime(value: 123, timescale: 1000), now: 125_000), 123_000)
    }

    func testBurstFramesKeepTheirCaptureSpacing() {
        var clock = PlayoutTimeline()
        let arrival: UInt64 = 3_000_000_000
        let a = clock.deadline(pts: 100_000, arrivalNs: arrival, audio: false)
        let b = clock.deadline(pts: 116_667, arrivalNs: arrival + 20_000_000, audio: false)
        let c = clock.deadline(pts: 133_334, arrivalNs: arrival + 20_000_000, audio: false)
        XCTAssertGreaterThan(b, a)
        XCTAssertEqual(c - b, 16_667_000)
    }

    func testJitterGrowsAndDecaysAndGapReanchors() {
        var clock = PlayoutTimeline()
        _ = clock.deadline(pts: 100_000, arrivalNs: 1_000_000_000, audio: false)
        _ = clock.deadline(pts: 120_000, arrivalNs: 1_095_000_000, audio: false)
        XCTAssertGreaterThan(clock.bufferUs, 60_000)
        for i in 1...160 {
            _ = clock.deadline(pts: 200_000 + UInt64(i) * 20_000, arrivalNs: 1_100_000_000 + UInt64(i) * 20_000_000, audio: false)
        }
        XCTAssertEqual(clock.bufferUs, 24_000)
        let restarted = clock.deadline(pts: 100, arrivalNs: 10_000_000_000, audio: true)
        XCTAssertEqual(restarted, 10_048_000_000)
    }

    func testAudioAndVideoStayOnSameTimelineDuringSixtySecondsOfJitter() throws {
        var clock = PlayoutTimeline()
        var schedule = AudioSchedule()
        var peakSkew: Int64 = 0
        for i in 0..<3000 {
            let first = UInt64(1_000_000 + i * 20_000)
            let now = (first + 100_000 + UInt64((i * 331) % 12_000)) * 1_000
            let video = clock.deadline(pts: first, arrivalNs: now, audio: false)
            for k in 0..<4 {
                let target = clock.deadline(pts: first + UInt64(k * 5_000), arrivalNs: now, audio: true)
                let plan = try XCTUnwrap(schedule.plan(deadline: target, now: now))
                XCTAssertEqual(plan.start != nil, i == 0 && k == 0)
                if k == 0 {
                    let start = schedule.nextNs - Int64(plan.frames) * 1_000_000_000 / 48_000
                    peakSkew = max(peakSkew, abs(start - Int64(video)))
                }
            }
        }
        XCTAssertLessThan(peakSkew, 3_000_000)
        XCTAssertNil(schedule.plan(deadline: 2_000_000, now: 200_000_000))
        XCTAssertNotNil(schedule.plan(deadline: 500_000_000, now: 490_000_000)?.start)
    }
}
