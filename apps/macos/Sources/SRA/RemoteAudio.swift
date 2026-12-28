import AVFoundation
import CoreMedia
import ScreenCaptureKit

enum RemotePCM {
    static let frames = 240
    static let channels = 2
    static let sampleRate = 48_000
    static let samplesPerBlock = frames * channels
    // 240 stereo frames * 2 channels * 2 bytes = 960 bytes (5ms @ 48kHz, matches Rust AUDIO_PCM_BYTES)
    static let byteCount = samplesPerBlock * MemoryLayout<Int16>.size
}

final class RemotePCMQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var bytes = Data()
    private var firstUs: UInt64 = 0

    init(capacity: Int = 10) {
        self.capacity = capacity
    }

    private static func quantize(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        return Int16((max(-1, min(1, sample)) * 32767).rounded()).littleEndian
    }

    func append(samples: UnsafeBufferPointer<Float>) {
        for start in stride(from: 0, to: samples.count, by: RemotePCM.samplesPerBlock) {
            let end = min(start + RemotePCM.samplesPerBlock, samples.count)
            let pcm = samples[start ..< end].map(Self.quantize)
            append(pcm.withUnsafeBytes { Data($0) })
        }
    }

    func append(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
        let count = min(left.count, right.count)
        guard count > 0 else { return }
        for start in stride(from: 0, to: count, by: RemotePCM.frames) {
            let end = min(start + RemotePCM.frames, count)
            var pcm = [Int16]()
            pcm.reserveCapacity((end - start) * 2)
            for i in start ..< end {
                pcm.append(Self.quantize(left[i]))
                pcm.append(Self.quantize(right[i]))
            }
            append(pcm.withUnsafeBytes { Data($0) })
        }
    }

    // ScreenCaptureKit delivers variable-sized buffers. Retain the timestamp
    // of the partial tail until the next complete 240-frame block is ready.
    func beginSample(_ pts: UInt64) {
        lock.withLock {
            let duration = UInt64(bytes.count / 4) * 1_000_000 / 48_000
            if bytes.isEmpty || abs(Int64(firstUs + duration) - Int64(pts)) > 30_000 {
                bytes.removeAll(keepingCapacity: true)
                firstUs = pts
            }
        }
    }

    func append(_ pcm: Data) {
        lock.withLock {
            bytes.append(pcm)
            let excess = (bytes.count / RemotePCM.byteCount - capacity) * RemotePCM.byteCount
            if excess > 0 {
                bytes.removeFirst(excess)
                firstUs += UInt64(excess / RemotePCM.byteCount) * 5_000
            }
        }
    }

    var hasBlock: Bool { lock.withLock { bytes.count >= RemotePCM.byteCount } }

    func takeTimed() -> [(UInt64, Data)] {
        lock.withLock {
            var blocks: [(UInt64, Data)] = []
            while blocks.count < 3, bytes.count >= RemotePCM.byteCount {
                blocks.append((firstUs, Data(bytes.prefix(RemotePCM.byteCount))))
                firstUs += 5_000
                bytes.removeFirst(RemotePCM.byteCount)
            }
            return blocks
        }
    }
}

final class AppAudioOutput: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    let queue = RemotePCMQueue()
    let ready: @Sendable () -> Void
    init(ready: @escaping @Sendable () -> Void) { self.ready = ready }
    private let lock = NSLock()
    private var failed = false

    var isFailed: Bool { lock.withLock { failed } }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { failed = true }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid,
              let format = sampleBuffer.formatDescription,
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              description.mFormatID == kAudioFormatLinearPCM,
              description.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              description.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              description.mBitsPerChannel == 32,
              description.mChannelsPerFrame == UInt32(RemotePCM.channels),
              description.mSampleRate == Double(RemotePCM.sampleRate) else { return }
        let nonInterleaved = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        queue.beginSample(MediaCaptureTime.microseconds(sampleBuffer.presentationTimeStamp))
        try? sampleBuffer.withAudioBufferList { list, _ in
            if nonInterleaved {
                guard list.count >= 2, description.mBytesPerFrame == 4,
                      let leftData = list[0].mData, let rightData = list[1].mData,
                      list[0].mDataByteSize >= MemoryLayout<Float>.size,
                      list[1].mDataByteSize >= MemoryLayout<Float>.size else { return }
                let leftCount = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
                let rightCount = Int(list[1].mDataByteSize) / MemoryLayout<Float>.size
                queue.append(
                    left: UnsafeBufferPointer(start: leftData.assumingMemoryBound(to: Float.self), count: leftCount),
                    right: UnsafeBufferPointer(start: rightData.assumingMemoryBound(to: Float.self), count: rightCount)
                )
            } else {
                guard list.count == 1, description.mBytesPerFrame == 8,
                      let data = list[0].mData,
                      list[0].mDataByteSize >= MemoryLayout<Float>.size * 2 else { return }
                let count = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
                queue.append(samples: UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
            }
        }
        ready()
    }
}

// A short-lived routing snapshot. The Rust session checks peer permissions
// and exact targets again before sending any returned PCM.
final class HostAudioReader: @unchecked Sendable {
    private let lock = NSLock()
    private var request: Data?
    private var outputs: [UInt64: AppAudioOutput] = [:]
    private var expires = ContinuousClock.now

    func invalidate() {
        lock.withLock {
            request = nil
            outputs.removeAll()
        }
    }

    func authorize(_ request: Data, outputs: [UInt64: AppAudioOutput]) {
        lock.withLock {
            self.request = request
            self.outputs = outputs
            expires = .now.advanced(by: .milliseconds(200))
        }
    }

    func read(_ request: Data) -> Data? {
        lock.withLock {
            guard self.request == request, .now < expires else { return nil }
            var bytes = Data()
            for (id, output) in outputs where !output.isFailed {
                for (pts, block) in output.queue.takeTimed() {
                    var instance = id.littleEndian
                    withUnsafeBytes(of: &instance) { bytes.append(contentsOf: $0) }
                    var mediaUs = pts.littleEndian
                    withUnsafeBytes(of: &mediaUs) { bytes.append(contentsOf: $0) }
                    bytes.append(block)
                }
                if output.queue.hasBlock { output.ready() }
            }
            return bytes
        }
    }
}

@MainActor
final class AppAudioCapture {
    private let stream: SCStream
    private let output: AppAudioOutput
    private var running = false
    private var cancelled = false
    private(set) var retryAfter: ContinuousClock.Instant?

    init(display: SCDisplay, excludingApplications: [SCRunningApplication], ready: @escaping @Sendable () -> Void = {}) {
        let output = AppAudioOutput(ready: ready)
        self.output = output
        let filter = SCContentFilter(display: display, excludingApplications: excludingApplications, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 16
        config.height = 16
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = RemotePCM.sampleRate
        config.channelCount = RemotePCM.channels
        stream = SCStream(filter: filter, configuration: config, delegate: output)
    }

    func start() async {
        guard !cancelled else { return }
        do {
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: DispatchQueue(label: "SRA.AppAudio"))
            try await stream.startCapture()
            if cancelled {
                try? await stream.stopCapture()
            } else {
                running = true
            }
        } catch {
            retryAfter = .now.advanced(by: .seconds(3))
        }
    }

    func stop() {
        cancelled = true
        guard running else { return }
        running = false
        Task { try? await stream.stopCapture() }
    }

    func reader() -> AppAudioOutput? {
        guard running, !cancelled else { return nil }
        if output.isFailed {
            if retryAfter == nil { retryAfter = .now.advanced(by: .seconds(3)) }
            return nil
        }
        return output
    }
}

final class RemoteAudioInbox: @unchecked Sendable {
    enum Packet {
        case pcm(Data, deadline: UInt64)
        case stop
    }

    private let lock = NSLock()
    private var pending: [UInt64: [Packet]] = [:]
    private var scheduled = false

    func append(instance: UInt64, packet: Packet) -> Bool {
        lock.withLock {
            guard pending[instance] != nil || pending.count < 16 else { return false }
            switch packet {
            case .stop:
                pending[instance] = [.stop]
            case .pcm:
                var packets = pending[instance] ?? []
                if packets.count >= 32 {
                    if case .stop = packets[0] { packets.remove(at: 1) } else { packets.removeFirst() }
                }
                packets.append(packet)
                pending[instance] = packets
            }
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
    }

    func drain() -> [UInt64: [Packet]] {
        lock.withLock {
            defer {
                pending.removeAll()
                scheduled = false
            }
            return pending
        }
    }

    func clear() {
        lock.withLock { pending.removeAll(); scheduled = false }
    }
}

// Schedule contiguous PCM, adjusting by a few samples to follow slow changes
// in the common playout clock without gaps between adjacent 5 ms blocks.
struct AudioSchedule {
    var nextNs: Int64 = 0
    mutating func plan(deadline: UInt64, now: UInt64) -> (start: UInt64?, frames: Int)? {
        let target = Int64(deadline)
        let current = Int64(now)
        guard target > current - 50_000_000 else { return nil }
        let restart = nextNs <= current || abs(target - nextNs) > 40_000_000
        if restart { nextNs = max(current + 8_000_000, target) }
        let start = restart ? UInt64(nextNs) : nil
        let correction = max(-5, min(5, Int((target - nextNs) / 200_000)))
        let frames = RemotePCM.frames + correction
        nextNs += Int64(frames) * 1_000_000_000 / Int64(RemotePCM.sampleRate)
        return (start, frames)
    }
}

final class RemoteAudioPlayer: @unchecked Sendable {
    private let worker = DispatchQueue(label: "SRA.Audio.Playout", qos: .userInteractive)
    private let inbox = RemoteAudioInbox()
    private let lock = NSLock()
    private var enabled = false
    private final class Track {
        let node = AVAudioPlayerNode()
        var schedule = AudioSchedule()
    }

    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(RemotePCM.sampleRate),
                                       channels: AVAudioChannelCount(RemotePCM.channels))!
    private let engine = AVAudioEngine()
    private var tracks: [UInt64: Track] = [:]
    private var restarts = 0
    private var late = 0

    func setEnabled(_ value: Bool) {
        lock.withLock {
            enabled = value
            if !value {
                inbox.clear()
                worker.async {
                    for instance in Array(self.tracks.keys) { self.stop(instance) }
                    self.restarts = 0
                    self.late = 0
                }
            }
        }
    }

    func append(instance: UInt64, packet: RemoteAudioInbox.Packet) {
        lock.withLock {
            guard enabled, inbox.append(instance: instance, packet: packet) else { return }
            worker.async {
                for (id, packets) in self.inbox.drain() {
                    for p in packets {
                        switch p {
                        case .pcm(let bytes, let target): self.play(bytes, instance: id, deadline: target)
                        case .stop: self.stop(id)
                        }
                    }
                }
            }
        }
    }

    func report(_ stats: AudioFlow) {
        worker.async {
            var result = stats
            result.restarts = self.restarts
            result.expired = self.late
            self.late = 0
            self.restarts = 0
            StageDiagnostics.buffer.append(.client, .audioFlow, audio: result)
        }
    }

    private func play(_ pcm: Data, instance: UInt64, deadline: UInt64) {
        guard pcm.count == RemotePCM.byteCount else { return }
        let track: Track
        if let existing = tracks[instance] {
            track = existing
        } else {
            guard tracks.count < 8 else { return }
            track = Track()
            tracks[instance] = track
            engine.attach(track.node)
            engine.connect(track.node, to: engine.mainMixerNode, format: format)
        }
        if !engine.isRunning {
            do { try engine.start() } catch { return }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let hadAudio = track.schedule.nextNs != 0
        guard let plan = track.schedule.plan(deadline: deadline, now: now),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(plan.frames)),
              let channels = buffer.floatChannelData else { late += 1; return }
        if plan.start != nil {
            if hadAudio { restarts += 1 }
            track.node.stop()
        }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBytes { bytes in
            func sample(_ i: Int, _ channel: Int) -> Float {
                let raw = bytes.loadUnaligned(fromByteOffset: 4 * i + channel * 2, as: Int16.self)
                return Float(Int16(littleEndian: raw)) / 32768
            }
            for i in 0 ..< plan.frames {
                let pos = Float(i * (RemotePCM.frames - 1)) / Float(plan.frames - 1)
                let j = min(Int(pos), RemotePCM.frames - 1)
                let fraction = pos - Float(j)
                for channel in 0 ..< 2 {
                    let a = sample(j, channel)
                    let b = sample(min(j + 1, RemotePCM.frames - 1), channel)
                    channels[channel][i] = a + (b - a) * fraction
                }
            }
        }
        track.node.scheduleBuffer(buffer)
        if let start = plan.start {
            let host = AVAudioTime.hostTime(forSeconds: Double(start) / 1_000_000_000)
            track.node.play(at: AVAudioTime(hostTime: host))
        }
    }

    private func stop(_ instance: UInt64) {
        guard let track = tracks.removeValue(forKey: instance) else { return }
        track.node.stop()
        engine.detach(track.node)
        if tracks.isEmpty { engine.stop() }
    }
}
