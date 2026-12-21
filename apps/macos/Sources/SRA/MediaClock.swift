import CoreMedia
import Foundation

enum MediaCaptureTime {
    // Both SCStreams normally report PTS in host time. Never use a timestamp
    // from a different clock domain (for example after a device restart).
    static func microseconds(_ pts: CMTime, now: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000) -> UInt64 {
        guard pts.isNumeric else { return now }
        let us = CMTimeConvertScale(pts, timescale: 1_000_000, method: .default).value
        guard us > 0, abs(us - Int64(now)) < 2_000_000 else { return now }
        return UInt64(us)
    }
}

// Map both remote capture streams onto one local host clock. Estimate the
// baseline from low-delay samples. A burst changes the buffer target, never
// the capture spacing of a whole batch of frames.
struct PlayoutTimeline {
    private var floorUs: Int64?
    private var mappingUs: Int64 = 0
    private var lastUs: Int64 = 0
    private var peakUs: Int64 = 0
    private var lastAudioUs: Int64?
    private(set) var bufferUs: Int64 = 32_000

    mutating func deadline(pts: UInt64, arrivalNs: UInt64, audio: Bool) -> UInt64 {
        guard pts > 0, pts < UInt64(Int64.max / 1_000) else { return arrivalNs }
        let arrival = Int64(arrivalNs / 1_000)
        let offset = arrival - Int64(pts)
        let elapsed = max(0, arrival - lastUs)
        if floorUs == nil || elapsed > 1_000_000 || abs(offset - (floorUs ?? offset)) > 2_000_000 {
            self = PlayoutTimeline()
            floorUs = offset
            bufferUs = audio ? 48_000 : 32_000
            mappingUs = offset + bufferUs
        }
        if audio { lastAudioUs = arrival }
        let withAudio = lastAudioUs.map { arrival - $0 < 300_000 } ?? false
        // Allow slow oscillator drift. A single late frame cannot push the
        // timeline arbitrarily far into the future.
        let floor = min(offset, (floorUs ?? offset) + min(500, elapsed / 500))
        floorUs = floor
        peakUs = max(min(70_000, offset - floor), peakUs - elapsed / 25)
        bufferUs = min(100_000, max(withAudio ? 48_000 : 24_000, peakUs + (withAudio ? 28_000 : 12_000)))
        let step = min(2_000, elapsed / 50)
        mappingUs += max(-step, min(step, floor + bufferUs - mappingUs))
        lastUs = max(lastUs, arrival)
        let target = min(arrival + 110_000, Int64(pts) + mappingUs)
        return UInt64(max(0, target)) * 1_000
    }
}

final class MediaClock: @unchecked Sendable {
    private let lock = NSLock()
    private var timeline = PlayoutTimeline()
    private var videoDeadlines: [UInt64: UInt64] = [:]
    private var lateVideo = 0
    private var lastInput: [UInt64: UInt64] = [:]

    func interact(window: UInt64, at now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            if lastInput.count >= 128 && lastInput[window] == nil { lastInput.removeAll() }
            lastInput[window] = now
        }
    }

    // Only accelerate the window being manipulated. The shared audio timeline
    // and other video windows continue without underruns or pitch changes.
    private func videoTarget(_ target: UInt64, window: UInt64, arrival: UInt64) -> UInt64 {
        guard let input = lastInput[window] else { return target }
        let elapsed = arrival - min(arrival, input)
        if elapsed >= 950_000_000 {
            lastInput[window] = nil
            return target
        }
        let fast = min(target, arrival + 4_000_000)
        guard elapsed > 350_000_000 else { return fast }
        let t = Double(elapsed - 350_000_000) / 600_000_000
        return fast + UInt64(Double(target - fast) * t * t * (3 - 2 * t))
    }

    func reset() {
        lock.withLock {
            timeline = PlayoutTimeline()
            videoDeadlines.removeAll()
            lastInput.removeAll()
            lateVideo = 0
        }
    }

    func deadline(pts: UInt64, arrivalNs: UInt64, video: UInt64? = nil) -> UInt64 {
        lock.withLock {
            let target = timeline.deadline(pts: pts, arrivalNs: arrivalNs, audio: video == nil)
            guard let video else { return target }
            if target < arrivalNs { lateVideo += 1 }
            if videoDeadlines.count >= 128 && videoDeadlines[video] == nil {
                videoDeadlines.removeAll()
            }
            let adjusted = videoTarget(target, window: video, arrival: arrivalNs)
            // Never reorder an already scheduled reference chain on mode change.
            let next = max(adjusted, (videoDeadlines[video] ?? 0) + 1_000)
            videoDeadlines[video] = next
            return next
        }
    }

    func report() -> (bufferMs: Int, late: Int) {
        lock.withLock {
            defer { lateVideo = 0 }
            return (Int(timeline.bufferUs / 1_000), lateVideo)
        }
    }
}
