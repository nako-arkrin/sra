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

    func append(_ pcm: Data) {
        lock.withLock {
            bytes.append(pcm)
            let excess = (bytes.count / RemotePCM.byteCount - capacity) * RemotePCM.byteCount
            if excess > 0 { bytes.removeFirst(excess) }
        }
    }

    func take() -> [Data] {
        lock.withLock {
            var blocks: [Data] = []
            while blocks.count < 3, bytes.count >= RemotePCM.byteCount {
                blocks.append(Data(bytes.prefix(RemotePCM.byteCount)))
                bytes.removeFirst(RemotePCM.byteCount)
            }
            return blocks
        }
    }
}

private final class AppAudioOutput: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    let queue = RemotePCMQueue()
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
    }
}

@MainActor
final class AppAudioCapture {
    private let stream: SCStream
    private let output: AppAudioOutput
    private var running = false
    private var cancelled = false
    private(set) var retryAfter: ContinuousClock.Instant?

    init(display: SCDisplay, excludingApplications: [SCRunningApplication]) {
        let output = AppAudioOutput()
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

    func take() -> [Data] {
        guard running else { return [] }
        if output.isFailed {
            if retryAfter == nil { retryAfter = .now.advanced(by: .seconds(3)) }
            return []
        }
        return output.queue.take()
    }
}

final class RemoteAudioInbox: @unchecked Sendable {
    enum Packet {
        case pcm(Data)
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
                if packets.count == 4 {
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
        lock.withLock { pending.removeAll() }
    }
}

@MainActor
final class RemoteAudioPlayer {
    @MainActor
    private final class Track {
        let node = AVAudioPlayerNode()
        var queued = 0
    }

    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(RemotePCM.sampleRate),
                                       channels: AVAudioChannelCount(RemotePCM.channels))!
    private let engine = AVAudioEngine()
    private var tracks: [UInt64: Track] = [:]

    func play(_ pcm: Data, instance: UInt64) {
        guard pcm.count == RemotePCM.byteCount,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(RemotePCM.frames)),
              let channels = buffer.floatChannelData else { return }
        let left = channels[0]
        let right = channels[1]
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
        guard track.queued < 6 else { return }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBytes { bytes in
            for i in 0 ..< RemotePCM.frames {
                let l = bytes.loadUnaligned(fromByteOffset: 4 * i, as: Int16.self)
                let r = bytes.loadUnaligned(fromByteOffset: 4 * i + 2, as: Int16.self)
                left[i] = Float(Int16(littleEndian: l)) / 32768
                right[i] = Float(Int16(littleEndian: r)) / 32768
            }
        }
        track.queued += 1
        track.node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak track] _ in
            DispatchQueue.main.async { track?.queued -= 1 }
        }
        if !track.node.isPlaying { track.node.play() }
    }

    func stop(instance: UInt64) {
        guard let track = tracks.removeValue(forKey: instance) else { return }
        track.node.stop()
        engine.detach(track.node)
        if tracks.isEmpty { engine.stop() }
    }

    func stopAll() {
        for instance in Array(tracks.keys) { stop(instance: instance) }
    }
}
