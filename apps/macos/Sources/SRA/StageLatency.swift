import Foundation

struct StageLatency: Codable, Equatable {
    enum Stage: String, CaseIterable {
        case capture, encode, rtt, decode, sendQueue, clientQueue

        func title(in bundle: Bundle = .main) -> String {
            switch self {
            case .capture: String(localized: "Frame Read", bundle: bundle)
            case .encode: String(localized: "Encode", bundle: bundle)
            case .rtt: String(localized: "Network RTT", bundle: bundle)
            case .sendQueue: String(localized: "Send Queue", bundle: bundle)
            case .clientQueue: String(localized: "Client Queue", bundle: bundle)
            case .decode: String(localized: "Decode", bundle: bundle)
            }
        }
    }

    let captureUs: UInt32?
    let encodeUs: UInt32?
    let rttUs: UInt32
    let decodeUs: UInt32?
    var sendQueueUs: UInt32?
    var clientQueueUs: UInt32?

    private enum CodingKeys: String, CodingKey {
        case captureUs = "capture_us"
        case encodeUs = "encode_us"
        case rttUs = "rtt_us"
        case decodeUs = "decode_us"
        case sendQueueUs = "send_queue_us"
        case clientQueueUs = "client_queue_us"
    }

    private func microseconds(_ stage: Stage) -> UInt32? {
        switch stage {
        case .capture: captureUs
        case .encode: encodeUs
        case .rtt: rttUs
        case .decode: decodeUs
        case .sendQueue: sendQueueUs
        case .clientQueue: clientQueueUs
        }
    }

    func milliseconds(_ stage: Stage) -> Double? {
        microseconds(stage).map { Double($0) / 1_000 }
    }

    func label(_ stage: Stage, in bundle: Bundle = .main) -> String {
        let value = milliseconds(stage).map {
            String(localized: "\($0.formatted(.number.precision(.fractionLength(1)))) ms", bundle: bundle)
        } ?? "—"
        return "\(stage.title(in: bundle)) \(value)"
    }

    func summary(in bundle: Bundle = .main) -> String {
        [Stage.capture, .encode, .rtt, .decode].map { label($0, in: bundle) }.joined(separator: " · ")
    }

    var slowestProcessingStage: Stage? {
        let measured: [(Stage, UInt32)] = [Stage.capture, .encode, .decode].compactMap { stage in
            microseconds(stage).map { (stage, $0) }
        }
        guard let (stage, duration) = measured.max(by: { $0.1 < $1.1 }), duration > 0,
              measured.filter({ $0.1 == duration }).count == 1 else { return nil }
        return stage
    }
}

struct LatencyThrottle {
    private var lastUpdate: ContinuousClock.Instant?

    mutating func allowsUpdate(at now: ContinuousClock.Instant) -> Bool {
        if let lastUpdate, now - lastUpdate < .milliseconds(250) { return false }
        lastUpdate = now
        return true
    }
}
