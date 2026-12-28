import Foundation

// Keep a slot until the last asynchronous consumer releases the coded frame.
// Never drop an individual P-frame and then feed its dependents to the decoder.
final class VideoBacklog: @unchecked Sendable {
    private final class Lane {
        var count = 0
        var broken = false
        var retryAt: UInt64 = 0
    }

    final class Ticket: @unchecked Sendable {
        private let state: () -> (valid: Bool, newer: Bool)
        private let release: () -> Void

        fileprivate init(state: @escaping () -> (Bool, Bool), release: @escaping () -> Void) {
            self.state = state
            self.release = release
        }
        var valid: Bool { state().valid }
        var hasNewer: Bool { state().newer }
        deinit { release() }
    }

    private let lock = NSLock()
    private var lanes: [UInt64: Lane] = [:]
    private let limit: Int

    init(limit: Int = 4) { self.limit = limit }

    func reset(_ window: UInt64? = nil) {
        lock.withLock {
            if let window { lanes[window] = nil } else { lanes.removeAll() }
        }
    }

    func reserve(window: UInt64, keyframe: Bool, now: UInt64 = DispatchTime.now().uptimeNanoseconds,
                 resync: @escaping () -> Void) -> Ticket? {
        var request = false
        let ticket: Ticket? = lock.withLock {
            var lane = lanes[window] ?? Lane()
            // A fresh keyframe supersedes a broken chain even while old consumers unwind.
            // Their tickets are invalidated by identity and cannot request another refresh.
            if keyframe && (lane.broken || lane.count >= limit) {
                lane = Lane()
            }
            lanes[window] = lane
            if lane.count == limit { lane.broken = true }
            if lane.broken {
                // Invalidate the queued chain first. Ask for an IDR only once
                // there is space, even if the IPC writer was blocked.
                guard lane.count == 0 else { return nil }
                if !keyframe {
                    if now >= lane.retryAt {
                        lane.retryAt = now + 300_000_000
                        request = true
                    }
                    return nil
                }
                lane.broken = false
            }
            lane.count += 1
            return Ticket(state: { [self] in
                lock.withLock { (lanes[window] === lane && !lane.broken, lane.count > 1) }
            }, release: { [self] in
                let refresh = lock.withLock {
                    lane.count -= 1
                    guard lane.count == 0, lanes[window] === lane else { return false }
                    if !lane.broken {
                        lanes[window] = nil
                        return false
                    }
                    lane.retryAt = DispatchTime.now().uptimeNanoseconds + 300_000_000
                    return true
                }
                if refresh { resync() }
            })
        }
        if request { resync() }
        return ticket
    }
}
