import Foundation
import OSLog

enum StageDiagnostics {
    static let buffer = DiagnosticBuffer()
    private static let log = Logger(subsystem: "io.github.nako-arkrin.sra", category: "stage")

    enum Event: String {
        case hostStarted = "host_started", peerConnected = "host_peer_connected", peerDisconnected = "host_peer_disconnected"
        case wallpaperPreview = "wallpaper_preview"
        case hostConnectionError = "host_connection_error"
        case discovered, connectAttempt = "connect_attempt", connectRejected = "connect_rejected"
        case pairingRequested = "pairing_requested", pairingDecision = "pairing_decision"
        case connected, handshake, connectionError = "connection_error", reconnecting, reconnectAttempt = "reconnect_attempt", disconnected
        case launchRequest = "launch_request", launchResult = "launch_result", launchAcknowledged = "launch_ack"
        case windowTimeout = "no_shareable_window", windowEnumeration = "window_enumeration"
        case windowEnumerationError = "window_enumeration_error", windowCandidate = "window_candidate"
        case windowCreate = "window_create", windowCreateSent = "window_create_sent"
        case windowPolicyRejected = "window_session_policy_rejected", windowClosed = "window_closed"
        case audioFlow = "audio_flow"
        case datagramFrames = "datagram_frames", recoveredShards = "recovered_shards", videoResyncs = "video_resyncs"
        case videoSend = "video_send"
        case delayedFrames = "frames_after_fence", partialTimeouts = "partial_frame_timeouts"
        case refreshRetries = "refresh_retries"
        case videoFlow = "video_flow", dragFlow = "drag_flow"
        case bitrateRejected = "bitrate_rejected"
        case streamStarted = "scstream_start_ok", streamError = "scstream_failed", streamStopped = "scstream_stopped"
        case streamFallback = "scstream_fallback", screenshotError = "fallback_screenshot_error"
        case firstFrameSent = "first_frame_sent", firstFrameDecoded = "first_frame_decoded"
        case firstFrameResync = "first_frame_resync", streamResyncRequested = "stream_resync_requested"
        case firstFrameTimeout = "first_frame_timeout", proxyOpened = "proxy_created", proxyFailed = "proxy_failed"
        case inputRejected = "input_rejected", quitRequest = "app_quit_request", quitResult = "app_quit_result"
        case quitRequested = "app_quit_requested", quitRejected = "app_quit_rejected"
        case virtualWindowMove = "virtual_window_move"
        case virtualDisplayUnavailable = "virtual_display_unavailable"
    }

    enum Side: String { case host, client }
    enum ConnectionPhase: String { case pairing, negotiation, admission, session_setup }

    enum Detail: String {
        case unknown, automatic, manual, accepted, declined, expired, busy, blocked, ok, failed
        case direct, lan, tailscale, relay, resumed, fresh, stopped, timeout, transport, unpaired
        case holePunch = "hole_punch"
        case trust_persistence, window_snapshot, protocol_mismatch, protocol_error
        case malformed, policy, permission, unavailable, workspace, identity, eligible
        case layer, size, offscreen_inactive, other_app, sharing_policy, process_identity, virtual_display, not_in_sc
        case recording_or_stopped, accessibility, display_creation, resize, start, rgba_conversion
        case window_handoff, existing_window_access_required
        case destroy, proxy_exit, session_ended
        case local_input_active, input_target_unavailable, screen_recording_denied
        case no_ax_window, held_input, not_focused, focus_not_confirmed, menu_recheck, text_recheck

        init(sanitizing raw: String?) {
            self = raw.flatMap(Self.init(rawValue:)) ?? .unknown
        }
    }

    static func record(_ side: Side, _ event: Event, _ detail: Detail? = nil,
                       window: UInt64? = nil, code: Int? = nil, count: Int? = nil, elapsedMs: Int? = nil,
                       phase: ConnectionPhase? = nil) {
        let message = buffer.append(side, event, detail, window: window, code: code, count: count,
                                    elapsedMs: elapsedMs, phase: phase)
        switch event {
        case .hostConnectionError, .windowEnumerationError, .streamError, .streamStopped, .screenshotError, .virtualDisplayUnavailable:
            log.error("\(message, privacy: .public)")
        default:
            log.notice("\(message, privacy: .public)")
        }
    }
}

// Only numeric timings and counts cross from the proxy into exported diagnostics.
struct FrameFlow: Codable {
    var durationMs: UInt64 = 0
    var received = 0
    var submitted = 0
    var maxArrivalMs: UInt64 = 0
    var maxGapMs: UInt64 = 0
    var dragSent: Int?
    var displayFPS: Int?
    var rendererDrops: Int?
    var peakRendererUs: UInt64?
    var desktop: Bool?
    var peak = StageLatency(captureUs: nil, encodeUs: nil, rttUs: 0, decodeUs: nil)

    var fields: String {
        var text = " duration_ms=\(durationMs) submitted=\(submitted) max_gap_ms=\(maxGapMs)"
        if let dragSent { text += " drag_sent=\(dragSent)" }
        else { text += " received=\(received) max_arrival_gap_ms=\(maxArrivalMs)" }
        if let desktop { text += desktop ? " mode=desktop" : " mode=app" }
        if let displayFPS, let rendererDrops { text += " display_fps=\(displayFPS) renderer_drops=\(rendererDrops)" }
        if let peakRendererUs { text += " peak_renderer_us=\(peakRendererUs)" }
        let prefix = dragSent == nil ? "peak_" : ""
        for (key, value) in [("rtt", Optional(peak.rttUs)), ("capture", peak.captureUs),
                             ("encode", peak.encodeUs), ("send_queue", peak.sendQueueUs),
                             ("client_queue", peak.clientQueueUs)] {
            if let value { text += " \(prefix)\(key)_us=\(value)" }
        }
        return text
    }
}

struct VideoSendStats: Decodable {
    let durationMs, frames, bytes, largestFrame, peakWriteUs, peakQueueUs: UInt64
    let sentPackets, lostPackets, bitratePercent: UInt64
    let targetFps, qualityReports, clientLate, clientSkipped, peakClientP90Us, pacedFrames, pacingUs: UInt64?
    let datagramFrames, videoShards, parityShards, videoFallbacks, fecPercent, expiredFrames: UInt64?
    let interactive: Bool?

    static func decode(_ data: Data) -> Self? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(Self.self, from: data)
    }

    var fields: String {
        " duration_ms=\(durationMs) frames=\(frames) bytes=\(bytes) largest_frame=\(largestFrame)"
            + " peak_write_us=\(peakWriteUs) peak_queue_us=\(peakQueueUs)"
            + " sent_packets=\(sentPackets) lost_packets=\(lostPackets) bitrate_percent=\(bitratePercent)"
            + " target_fps=\(targetFps ?? 0) quality_reports=\(qualityReports ?? 0) interactive=\(interactive == true ? 1 : 0)"
            + " client_late=\(clientLate ?? 0) client_skipped=\(clientSkipped ?? 0) peak_client_p90_us=\(peakClientP90Us ?? 0)"
            + " paced_frames=\(pacedFrames ?? 0) pacing_us=\(pacingUs ?? 0)"
            + " datagram_frames=\(datagramFrames ?? 0) video_shards=\(videoShards ?? 0) parity_shards=\(parityShards ?? 0)"
            + " video_fallbacks=\(videoFallbacks ?? 0) fec_percent=\(fecPercent ?? 0) expired_frames=\(expiredFrames ?? 0)"
    }
}

struct VideoFlowMeter {
    private var start: UInt64?
    private var lastArrival: UInt64?
    private var lastSubmission: UInt64?
    private var flow = FrameFlow()

    mutating func sample(arrival: UInt64, now: UInt64, submitted: Bool, latency: StageLatency?, rendererUs: UInt64 = 0) -> FrameFlow? {
        guard now >= arrival else { return nil }
        if let previous = lastArrival, arrival < previous || arrival - previous > 2_000_000_000 {
            self = Self() // A static window produces no frames.
        }
        if start == nil { start = now }
        flow.received += 1
        flow.peakRendererUs = max(flow.peakRendererUs ?? 0, rendererUs)
        flow.maxArrivalMs = max(flow.maxArrivalMs, (arrival - (lastArrival ?? arrival)) / 1_000_000)
        lastArrival = arrival
        flow.maxGapMs = max(flow.maxGapMs, (now - (lastSubmission ?? start ?? now)) / 1_000_000)
        if submitted {
            lastSubmission = now
            flow.submitted += 1
        }
        func maximum(_ previous: UInt32?, _ sample: UInt32?) -> UInt32? {
            guard let sample else { return previous }
            return max(previous ?? 0, sample)
        }
        var peak = flow.peak
        peak.clientQueueUs = max(peak.clientQueueUs ?? 0, UInt32(clamping: (now - arrival) / 1_000))
        if let latency {
            peak = StageLatency(captureUs: maximum(peak.captureUs, latency.captureUs),
                                encodeUs: maximum(peak.encodeUs, latency.encodeUs),
                                rttUs: max(peak.rttUs, latency.rttUs), decodeUs: nil,
                                sendQueueUs: maximum(peak.sendQueueUs, latency.sendQueueUs),
                                clientQueueUs: peak.clientQueueUs)
        }
        flow.peak = peak
        flow.durationMs = (now - (start ?? now)) / 1_000_000
        guard flow.durationMs >= 5_000 else { return nil }
        let report = flow
        flow = FrameFlow()
        start = now
        return report
    }
}

final class DiagnosticBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let started = ContinuousClock.now
    private var entries: [String?]
    private var next = 0
    private var windows: [StageDiagnostics.Side: [UInt64: Int]] = [:]
    private var nextWindow = 0

    init(capacity: Int = 500) {
        precondition(capacity > 0)
        entries = Array(repeating: nil, count: capacity)
    }

    @discardableResult
    func append(_ side: StageDiagnostics.Side, _ event: StageDiagnostics.Event, _ detail: StageDiagnostics.Detail? = nil,
                window: UInt64? = nil, code: Int? = nil, count: Int? = nil, elapsedMs: Int? = nil,
                phase: StageDiagnostics.ConnectionPhase? = nil, flow: FrameFlow? = nil,
                send: VideoSendStats? = nil, audio: AudioFlow? = nil) -> String {
        lock.lock()
        defer { lock.unlock() }
        let time = started.duration(to: .now).components
        let milliseconds = time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000
        var line = "+\(milliseconds)ms \(side.rawValue) \(event.rawValue)"
        if let detail { line += " result=\(detail.rawValue)" }
        if let phase { line += " phase=\(phase.rawValue)" }
        if let window {
            if windows[side]?[window] == nil {
                if windows[side, default: [:]].count == entries.count { windows[side]?.removeAll() }
                nextWindow += 1
                windows[side, default: [:]][window] = nextWindow
            }
            if let number = windows[side]?[window] { line += " window=#\(number)" }
        }
        if let code { line += " code=\(code)" }
        if let count { line += " count=\(count)" }
        if let elapsedMs { line += " elapsed_ms=\(elapsedMs)" }
        if let flow { line += flow.fields }
        if let send { line += send.fields }
        if let audio { line += audio.fields }
        entries[next] = line
        next = (next + 1) % entries.count
        return line
    }

    func report(role: DeviceRole, bundle: Bundle = .main, os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        func numericVersion(_ key: String) -> String? {
            guard let raw = bundle.object(forInfoDictionaryKey: key) as? String else { return nil }
            let stripped = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
            guard stripped.range(of: #"^[0-9]+(\.[0-9]+)*$"#, options: .regularExpression) != nil else { return nil }
            return stripped
        }
        let rawShort = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let versionLine: String
        if let rawShort, let calver = SRAVersion.parse(rawShort) {
            if let build = numericVersion("CFBundleVersion"), build != calver.plistVersion {
                versionLine = "Version: \(calver.tagVersion) (build \(build))"
            } else {
                versionLine = "Version: \(calver.tagVersion)"
            }
        } else {
            let short = numericVersion("CFBundleShortVersionString") ?? "unknown"
            if let build = numericVersion("CFBundleVersion"), build != short {
                versionLine = "Version: \(short) (build \(build))"
            } else {
                versionLine = "Version: \(short)"
            }
        }
        let commit = bundle.object(forInfoDictionaryKey: "SRASourceCommit") as? String
        let revision = commit.flatMap { $0.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) == nil ? nil : $0 }
        let mode = role == .both ? "host+client" : role == .host ? "host" : "client"
        lock.lock()
        let events = (entries[next...] + entries[..<next]).compactMap { $0 }
        lock.unlock()
        return [
            "SRA Diagnostics",
            versionLine,
            "Commit: \(revision ?? "unknown")",
            "macOS: \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "Role: \(mode)",
            "Events (relative to app start):",
        ].joined(separator: "\n") + "\n" + (events.isEmpty ? "(no events yet)" : events.joined(separator: "\n"))
    }
}

struct SRAVersion: Equatable, Sendable {
    let yy: Int
    let month: Int
    let day: Int
    let release: Int

    var plistVersion: String {
        String(format: "%02d.%02d%02d.%d", yy, month, day, release)
    }

    var tagVersion: String {
        "v\(plistVersion)"
    }

    static func parse(_ raw: String) -> SRAVersion? {
        let trimmed = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let yyPart = parts[0]
        let mmddPart = parts[1]
        let releasePart = parts[2]
        guard yyPart.count == 2, yyPart.allSatisfy(\.isASCIIWholeNumber),
              mmddPart.count == 4, mmddPart.allSatisfy(\.isASCIIWholeNumber),
              !releasePart.isEmpty, releasePart.first != "0", releasePart.allSatisfy(\.isASCIIWholeNumber),
              let yy = Int(yyPart),
              let month = Int(mmddPart.prefix(2)),
              let day = Int(mmddPart.suffix(2)),
              let release = Int(releasePart), release >= 1,
              (1...12).contains(month),
              (1...daysInMonth(month: month, year: 2000 + yy)).contains(day) else {
            return nil
        }
        return SRAVersion(yy: yy, month: month, day: day, release: release)
    }

    static func displayVersion(bundle: Bundle = .main) -> String? {
        guard let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return nil
        }
        return parse(raw)?.tagVersion
    }

    private static func daysInMonth(month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12:
            return 31
        case 4, 6, 9, 11:
            return 30
        case 2:
            let isLeap = (year.isMultiple(of: 4) && !year.isMultiple(of: 100)) || year.isMultiple(of: 400)
            return isLeap ? 29 : 28
        default:
            return 0
        }
    }
}

private extension Character {
    var isASCIIWholeNumber: Bool {
        guard let ascii = asciiValue else { return false }
        return ascii >= 48 && ascii <= 57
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

struct AudioFlow {
    let received, recovered, concealed, late, resets, bufferMs, lateVideo: Int
    var restarts = 0
    var expired = 0

    init(_ values: [String: Any], bufferMs: Int, lateVideo: Int) {
        received = values["received"] as? Int ?? 0
        recovered = values["recovered"] as? Int ?? 0
        concealed = values["concealed"] as? Int ?? 0
        late = values["late"] as? Int ?? 0
        resets = values["resets"] as? Int ?? 0
        self.bufferMs = bufferMs
        self.lateVideo = lateVideo
    }

    var fields: String {
        " received=\(received) recovered=\(recovered) concealed=\(concealed) late=\(late) resets=\(resets)"
        + " target_ms=\(bufferMs) restarts=\(restarts) expired=\(expired) video_late=\(lateVideo)"
    }
}
