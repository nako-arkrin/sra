import Foundation

struct StageLatency: Codable, Equatable {
    enum Stage: String, CaseIterable {
        case capture, encode, rtt, decode

        var title: String {
            self == .rtt ? "RTT" : rawValue.capitalized
        }
    }

    let captureUs: UInt32?
    let encodeUs: UInt32?
    let rttUs: UInt32
    let decodeUs: UInt32

    private enum CodingKeys: String, CodingKey {
        case captureUs = "capture_us"
        case encodeUs = "encode_us"
        case rttUs = "rtt_us"
        case decodeUs = "decode_us"
    }

    private func microseconds(_ stage: Stage) -> UInt32? {
        switch stage {
        case .capture: captureUs
        case .encode: encodeUs
        case .rtt: rttUs
        case .decode: decodeUs
        }
    }

    func milliseconds(_ stage: Stage) -> Double? {
        microseconds(stage).map { Double($0) / 1_000 }
    }

    func label(_ stage: Stage) -> String {
        let value = milliseconds(stage).map { "\($0.formatted(.number.precision(.fractionLength(1)))) ms" } ?? "—"
        return "\(stage.title) \(value)"
    }

    var summary: String {
        Stage.allCases.map(label).joined(separator: " · ")
    }

    var bottleneck: Stage? {
        let measured = Stage.allCases.compactMap { stage in microseconds(stage).map { (stage, $0) } }
        guard let (stage, duration) = measured.max(by: { $0.1 < $1.1 }), duration > 0,
              measured.filter({ $0.1 == duration }).count == 1 else { return nil }
        return stage
    }
}
