import Foundation

struct VideoQualityReport: Codable, Equatable {
    let durationMs, received, submitted, late, backlogged, queueP90Us: Int

    func command(window: UInt64) -> [String: Any] {
        let report: [String: Any] = [
            "window": ["value": window], "duration_ms": durationMs,
            "received": received, "submitted": submitted, "late": late,
            "backlogged": backlogged, "queue_p90_us": queueP90Us
        ]
        return ["command": "video_quality", "report": report]
    }
}

// No polling or feedback for a stationary window. Measure local queue time
// independently of the intentional playback delay and network transit time.
struct VideoQualityMeter {
    private var start: UInt64?
    private var samples: [Int] = []
    private var submitted = 0
    private var late = 0
    private var backlogged = 0

    mutating func sample(arrival: UInt64, now: UInt64, deadline: UInt64,
                         presented: Bool, rendererBusy: Bool) -> VideoQualityReport? {
        guard now >= arrival else { return nil }
        if let start, now < start || now - start > 1_500_000_000 {
            self = Self()
        }
        let origin = start ?? now
        start = origin
        if samples.count < 240 {
            samples.append(Int(min((now - arrival) / 1_000, 2_000_000)))
            if presented { submitted += 1 }
            if now > deadline && now - deadline > 16_667_000 { late += 1 }
            if rendererBusy { backlogged += 1 }
        }
        let duration = Int((now - origin) / 1_000_000)
        guard duration >= 500 else { return nil }
        defer { self = Self(); start = now }
        let n = samples.count
        // A quiet desktop is normal. Sparse arrivals with real renderer pressure still matter.
        guard n >= 6 || late > 0 || backlogged > 0 || submitted < n ||
              samples.contains(where: { $0 >= 25_000 }) else { return nil }
        return VideoQualityReport(durationMs: duration, received: n, submitted: submitted,
                                  late: late, backlogged: backlogged,
                                  queueP90Us: samples.sorted()[(n * 9 - 1) / 10])
    }
}
