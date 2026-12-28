import AppKit
import Foundation
import CoreMedia
import XCTest
@testable import SRA

final class VideoCodecTests: XCTestCase {
    @MainActor
    func testWindowSubmitsARealKeyframe() async throws {
        guard VideoToolboxCodec.isAvailable else { throw XCTSkip("VideoToolbox unavailable") }
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 11), app: .init(value: "mock"),
                                    title: "Video test", bounds: .init(width: 128, height: 128))
        let window = RemoteWindow(surface: surface) { _ in }
        defer { window.close() }
        let codec = VideoToolboxCodec()
        let pixels = makeColorFrame(width: 128, height: 128, r: 120, g: 80, b: 20)
        let frame = try XCTUnwrap(codec.encode(window: 11, width: 128, height: 128, forceKeyframe: true, rgba: pixels))
        let packet = try XCTUnwrap(VideoToolboxCodec.DisplayPacket(frame.data, codec: frame.codec))
        var results: [Bool] = []
        window.displayVideo(packet, width: 128, height: 128, codec: frame.codec, keyframe: true,
                            decodeOnly: false, deadlineNs: DispatchTime.now().uptimeNanoseconds) { results.append($0) }
        if results.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(results, [true])
    }

    @MainActor
    func testPersistentAspectMismatchRefitsTheWindowWithoutResizingTheHost() async throws {
        guard VideoToolboxCodec.isAvailable else { throw XCTSkip("VideoToolbox unavailable") }
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 11), app: nil, title: "Sizing",
                                    bounds: .init(width: 480, height: 256))
        let controller = RemoteWindow(surface: surface, deliver: { _ in }, requestResize: { _, _ in XCTFail() })
        defer { controller.close() }
        let canvas = try XCTUnwrap(controller.window?.contentView as? RemoteCanvas)
        let codec = VideoToolboxCodec()
        let pixels = makeColorFrame(width: 440, height: 256, r: 120, g: 80, b: 20)
        let frame = try XCTUnwrap(codec.encode(window: 11, width: 440, height: 256, forceKeyframe: true, rgba: pixels))
        let packet = try XCTUnwrap(VideoToolboxCodec.DisplayPacket(frame.data, codec: frame.codec))
        controller.displayVideo(packet, width: 440, height: 256, codec: frame.codec, keyframe: true,
                                decodeOnly: false, deadlineNs: DispatchTime.now().uptimeNanoseconds) { XCTAssertTrue($0) }
        XCTAssertEqual(canvas.bounds.width, 480)
        try await Task.sleep(for: .milliseconds(430))
        XCTAssertEqual(canvas.bounds.size, CGSize(width: 440, height: 256))
        XCTAssertEqual(canvas.imageRect, canvas.bounds)
        XCTAssertEqual(controller.surface.bounds?.width, 480)
    }

    func testPreparedVideoKeepsReferenceFramesButOnlyDisplaysCurrentFrame() throws {
        guard VideoToolboxCodec.isAvailable else { throw XCTSkip("VideoToolbox unavailable") }
        let codec = VideoToolboxCodec()
        var format: CMVideoFormatDescription?
        for index in 0..<10 {
            let pixels = makeColorFrame(width: 128, height: 128, r: UInt8(index * 20), g: 80, b: 20)
            let frame = try XCTUnwrap(codec.encode(window: 11, width: 128, height: 128,
                                                   forceKeyframe: index == 0, rgba: pixels))
            let packet = try XCTUnwrap(VideoToolboxCodec.DisplayPacket(frame.data, codec: frame.codec))
            if frame.keyframe {
                format = VideoToolboxCodec.makeFormatDescription(codec: frame.codec, parameterSets: packet.parameters)
            }
            let skip = !frame.keyframe && index < 9
            let deadline = UInt64(1_000_000_000 + index * 16_666_667)
            let sample = try XCTUnwrap(VideoToolboxCodec.makeDisplaySampleBuffer(
                from: packet, format: try XCTUnwrap(format), decodeOnly: skip, deadlineNs: deadline))
            XCTAssertEqual(sample.presentationTimeStamp, CMTime(value: Int64(deadline), timescale: 1_000_000_000))
            let flags = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                                      as? [[CFString: Any]])
            XCTAssertEqual(flags.first?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool, skip)
            XCTAssertEqual(flags.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool, false)
        }
        XCTAssertNil(VideoToolboxCodec.DisplayPacket(Data([0, 1, 2]), codec: 1))
    }

    func testAdaptiveBitrateBoundsAndRecovery() {
        XCTAssertEqual(VideoToolboxCodec.targetBitrate(width: 1920, height: 1080, hevc: true, percent: 60), 7_464_960)
        XCTAssertEqual(VideoToolboxCodec.targetBitrate(width: 128, height: 128, hevc: false, percent: 10), 1_000_000)
        XCTAssertEqual(VideoToolboxCodec.targetBitrate(width: 3840, height: 2160, hevc: false, percent: 100), 25_000_000)
        XCTAssertEqual(VideoToolboxCodec.targetBitrate(width: 3840, height: 2160, hevc: true, percent: 100, desktop: true), 32_000_000)
    }

    private func makeColorFrame(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> Data {
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<(width * height) {
                let idx = i * 4
                ptr[idx] = r
                ptr[idx + 1] = g
                ptr[idx + 2] = b
                ptr[idx + 3] = 255
            }
        }
        return data
    }

    func testVideoToolboxRoundTripKeyframeAndDelta() throws {
        guard VideoToolboxCodec.isAvailable else {
            throw XCTSkip("VideoToolbox hardware/software H.264 codec unavailable in this environment")
        }
        let codec = VideoToolboxCodec()
        let width = 128
        let height = 128
        let first = makeColorFrame(width: width, height: height, r: 220, g: 40, b: 60)
        let second = makeColorFrame(width: width, height: height, r: 40, g: 180, b: 220)

        let encoded1 = try XCTUnwrap(codec.encode(
            window: 7,
            width: width,
            height: height,
            forceKeyframe: true,
            rgba: first
        ))
        XCTAssertEqual(encoded1.codec, VideoToolboxCodec.codecH264)
        XCTAssertTrue(encoded1.keyframe)
        XCTAssertGreaterThan(encoded1.data.count, 4)

        let decoded1 = try XCTUnwrap(codec.decode(
            window: 7,
            width: width,
            height: height,
            codec: encoded1.codec,
            keyframe: encoded1.keyframe,
            bitstream: encoded1.data
        ))
        XCTAssertEqual(decoded1.count, width * height * 4)
        // Center pixel should be close to red-ish (220, 40, 60) within H.264 YUV conversion tolerance.
        let center = ((height / 2) * width + (width / 2)) * 4
        XCTAssertGreaterThan(Int(decoded1[center]), 170)
        XCTAssertLessThan(Int(decoded1[center + 1]), 90)
        XCTAssertLessThan(Int(decoded1[center + 2]), 110)

        let encoded2 = try XCTUnwrap(codec.encode(
            window: 7,
            width: width,
            height: height,
            forceKeyframe: false,
            rgba: second
        ))
        let decoded2 = try XCTUnwrap(codec.decode(
            window: 7,
            width: width,
            height: height,
            codec: encoded2.codec,
            keyframe: encoded2.keyframe,
            bitstream: encoded2.data
        ))
        XCTAssertEqual(decoded2.count, width * height * 4)
        XCTAssertLessThan(Int(decoded2[center]), 95)
        XCTAssertGreaterThan(Int(decoded2[center + 1]), 130)
        XCTAssertGreaterThan(Int(decoded2[center + 2]), 170)

        codec.resetAll()
    }

    func testBinaryRequestBridgeRoundTripAndMalformedRejection() throws {
        guard VideoToolboxCodec.isAvailable else {
            throw XCTSkip("VideoToolbox codec unavailable in this environment")
        }
        let codec = VideoToolboxCodec()
        let width: UInt32 = 64
        let height: UInt32 = 64
        let rgba = makeColorFrame(width: Int(width), height: Int(height), r: 50, g: 200, b: 80)

        var encodeReq = Data()
        var windowBE = UInt64(42).bigEndian
        var widthBE = width.bigEndian
        var heightBE = height.bigEndian
        encodeReq.append(Data(bytes: &windowBE, count: 8))
        encodeReq.append(Data(bytes: &widthBE, count: 4))
        encodeReq.append(Data(bytes: &heightBE, count: 4))
        encodeReq.append(1) // force_keyframe
        encodeReq.append(rgba)

        let encodedReply = try XCTUnwrap(codec.handleRequest("video_encode", body: encodeReq))
        XCTAssertGreaterThan(encodedReply.count, 2)

        var decodeReq = Data()
        decodeReq.append(Data(bytes: &windowBE, count: 8))
        decodeReq.append(Data(bytes: &widthBE, count: 4))
        decodeReq.append(Data(bytes: &heightBE, count: 4))
        decodeReq.append(encodedReply[0]) // codec
        decodeReq.append(encodedReply[1]) // keyframe
        decodeReq.append(encodedReply.subdata(in: 2..<encodedReply.count))

        let decodedReply = try XCTUnwrap(codec.handleRequest("video_decode", body: decodeReq))
        XCTAssertEqual(decodedReply.count, 8 + Int(width) * Int(height) * 4)

        // Reset calls succeed cleanly.
        let windowJSON = Data("42".utf8)
        XCTAssertEqual(codec.handleRequest("video_reset", body: windowJSON), Data())
        XCTAssertEqual(codec.handleRequest("video_decode_reset", body: windowJSON), Data())

        // Malformed / truncated requests fail safely.
        XCTAssertNil(codec.handleRequest("video_encode", body: Data([1, 2, 3])))
        XCTAssertNil(codec.handleRequest("video_decode", body: Data([1, 2, 3])))
        XCTAssertNil(codec.handleRequest("unknown_op", body: Data()))
    }

    func testDecodeRejectsExcessiveNALUCount() {
        let codec = VideoToolboxCodec()
        var crafted = Data()
        crafted.reserveCapacity((VideoToolboxCodec.maxNALUCount + 10) * 4)
        for _ in 0..<(VideoToolboxCodec.maxNALUCount + 10) {
            crafted.append(contentsOf: [0x00, 0x00, 0x01, 0x65])
        }
        XCTAssertNil(codec.decode(
            window: 99,
            width: 64,
            height: 64,
            codec: VideoToolboxCodec.codecH264,
            keyframe: true,
            bitstream: crafted
        ))
    }
}
