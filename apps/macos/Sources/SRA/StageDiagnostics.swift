import Foundation
import OSLog

enum StageDiagnostics {
    static let log = Logger(subsystem: "io.github.nako-arkrin.sra", category: "stage")

    static func captureError(_ error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain):\(error.code)"
    }
}

struct LaunchStageWatch {
    static let windowTimeout: Duration = .seconds(8)
    static let firstFrameResyncDelays: [Duration] = [.seconds(1), .seconds(2)]
    static let firstFrameTimeoutRemainder: Duration = .seconds(3)
    static let frameTimeout: Duration = .seconds(6)

    private var launches: [UInt64: UUID] = [:]
    private var frames: [UInt64: UUID] = [:]

    mutating func launched(_ instance: UInt64) -> UUID {
        let token = UUID()
        launches[instance] = token
        return token
    }

    mutating func cancel(instance: UInt64?) {
        if let instance { launches.removeValue(forKey: instance) }
    }

    mutating func found(window: UInt64, instance: UInt64?) -> UUID {
        if let instance { launches.removeValue(forKey: instance) }
        let token = UUID()
        frames[window] = token
        return token
    }

    mutating func end(window: UInt64) -> Bool {
        frames.removeValue(forKey: window) != nil
    }

    mutating func missingWindow(instance: UInt64, token: UUID) -> Bool {
        guard launches[instance] == token else { return false }
        launches.removeValue(forKey: instance)
        return true
    }

    func missingFrame(window: UInt64, token: UUID) -> Bool { frames[window] == token }

    func isWaiting(for window: UInt64) -> Bool { frames[window] != nil }

    func reportFrameTimeout(window: UInt64, token: UUID, report: () -> Void) {
        guard missingFrame(window: window, token: token) else { return }
        report()
    }

    mutating func keepFrameWaits(for windows: Set<UInt64>) {
        launches.removeAll()
        frames = frames.filter { windows.contains($0.key) }
    }
}
