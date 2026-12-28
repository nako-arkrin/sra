import ScreenCaptureKit
import XCTest
@testable import SRA

@MainActor
final class WindowCaptureTests: XCTestCase {
    private let size = WindowCaptureSize(width: 2, height: 1)

    func testCaptureRequestAcceptsDocumentedObjectAndLegacyWindowID() throws {
        let decoder = JSONDecoder()
        let current = try decoder.decode(WindowCaptureRequest.self, from: Data(#"{"window":7,"refresh":false}"#.utf8))
        XCTAssertEqual(current.window, 7)
        XCTAssertFalse(current.refresh)
        XCTAssertFalse(current.legacy)
        XCTAssertEqual(current.bitratePercent, 100)
        let reduced = try decoder.decode(WindowCaptureRequest.self,
                                         from: Data(#"{"window":7,"refresh":true,"allow_video":true,"bitrate_percent":60}"#.utf8))
        XCTAssertTrue(reduced.allowVideo)
        XCTAssertEqual(reduced.bitratePercent, 60)
        let legacy = try decoder.decode(WindowCaptureRequest.self, from: Data("7".utf8))
        XCTAssertEqual(legacy.window, 7)
        XCTAssertTrue(legacy.refresh)
        XCTAssertTrue(legacy.legacy)
    }

    func testCaptureSizeFallsBackToWindowFrameWhenContentRectOrScaleIsZero() {
        let fallback = CGRect(x: 0, y: 0, width: 800, height: 600)
        XCTAssertEqual(
            WindowCaptureSize(contentSize: .zero, fallbackFrame: fallback, pointPixelScale: 0),
            WindowCaptureSize(width: 800, height: 600)
        )
        XCTAssertEqual(
            WindowCaptureSize(contentSize: CGSize(width: 2400, height: 1600), fallbackFrame: fallback, pointPixelScale: 2),
            WindowCaptureSize(width: 3240, height: 2160)
        )
    }

    func testClampedSourceRectStaysStrictlyInsideDisplayBounds() {
        let display = CGRect(x: 1000, y: 0, width: 1728, height: 1116)
        XCTAssertEqual(
            MacHostBackend.clampedSourceRect(windowFrame: CGRect(x: 2000.4, y: 500.2, width: 900, height: 800), displayFrame: display),
            CGRect(x: 1000, y: 500, width: 728, height: 616)
        )
        XCTAssertEqual(
            MacHostBackend.clampedSourceRect(windowFrame: CGRect(x: 900, y: -50, width: 300, height: 200), displayFrame: display),
            CGRect(x: 0, y: 0, width: 200, height: 150)
        )
        XCTAssertNil(
            MacHostBackend.clampedSourceRect(windowFrame: CGRect(x: 0, y: 0, width: 500, height: 400), displayFrame: display)
        )
    }

    func testCornerMattePreservesSolidMenuAndSquareEdges() {
        let width = 160, height = 60
        for value in [UInt8(255), 0] {
            var pixels = [UInt8](repeating: value, count: width * height * 4)
            for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
            let original = pixels
            pixels.withUnsafeMutableBufferPointer {
                WindowCaptureSize.stripCornerMatte(from: $0.baseAddress!, width: width, height: height)
            }
            XCTAssertTrue(original == pixels)
        }
    }

    func testStripCornerMatteClearsUniformWhiteCornersWithoutTouchingInterior() {
        let w = 20, h = 20
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                let inCorner = (x < 3 && y < 3) || (x >= w - 3 && y < 3) || (x < 3 && y >= h - 3) || (x >= w - 3 && y >= h - 3)
                if inCorner {
                    pixels[o] = 255; pixels[o + 1] = 255; pixels[o + 2] = 255; pixels[o + 3] = 255
                } else {
                    pixels[o] = 76; pixels[o + 1] = 76; pixels[o + 2] = 76; pixels[o + 3] = 255
                }
            }
        }
        // Simulate anti-aliased outer corner pixel like (204,204,204) seen on macOS 26/27 NSMenu captures.
        pixels[0] = 204; pixels[1] = 204; pixels[2] = 204; pixels[3] = 255
        pixels.withUnsafeMutableBufferPointer { buf in
            WindowCaptureSize.stripCornerMatte(from: buf.baseAddress!, width: w, height: h)
        }
        XCTAssertEqual(pixels[3], 0)
        XCTAssertEqual(pixels[(1 * w + 1) * 4 + 3], 0)
        XCTAssertEqual(pixels[(10 * w + 10) * 4 + 3], 255)
        XCTAssertEqual(pixels[(10 * w + 10) * 4], 76)
    }

    func testFrameReadyCoalescesUntilPulledAndSurvivesRefresh() {
        let wake = expectation(description: "One wake per unread batch")
        wake.expectedFulfillmentCount = 2
        wake.assertForOverFulfill = true
        let output = WindowStreamOutput(frameReady: { wake.fulfill() })
        output.expect(size)
        for i in 1...8 {
            output.receive(status: .complete, size: size) { Data([UInt8(i)]) }
        }
        XCTAssertEqual(output.frame(refresh: false), .frame(Data([8])))
        XCTAssertEqual(output.frame(refresh: false), .unchanged)
        XCTAssertEqual(output.frame(refresh: true), .frame(Data([8])))
        output.receive(status: .complete, size: size) { Data([9]) }
        output.clear()
        XCTAssertEqual(output.frame(refresh: true), .unchanged)
        wait(for: [wake], timeout: 1)
    }

    func testVideoPullCoalescesBeforeEncodingAndRefreshesFromRetainedPixel() async throws {
        guard VideoToolboxCodec.isAvailable else { throw XCTSkip("VideoToolbox unavailable") }
        let output = WindowStreamOutput(window: 9, videoCodec: VideoToolboxCodec())
        let size = WindowCaptureSize(width: 128, height: 128, useVideo: true)
        output.expect(size)
        defer { output.clear() }
        for _ in 0..<8 {
            var pixel: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
            XCTAssertEqual(CVPixelBufferCreate(nil, size.width, size.height,
                                               kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                               attributes, &pixel), kCVReturnSuccess)
            output.receiveVideo(try XCTUnwrap(pixel), mediaUs: 123456)
        }
        let first = await output.readFrame(refresh: false, bitratePercent: 100)
        guard case .frame(let bytes) = first else { return XCTFail("Expected a video frame") }
        XCTAssertGreaterThan(bytes.count, 23)
        XCTAssertEqual(bytes[15..<23].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }, 123456)
        XCTAssertEqual(bytes[2], 1)
        XCTAssertEqual(output.frame(refresh: false), .unchanged)
        let refreshed = await output.readFrame(refresh: true, bitratePercent: 60)
        guard case .frame(let key) = refreshed else { return XCTFail("Expected a refresh keyframe") }
        XCTAssertEqual(key[2], 1)
    }

    func testStreamKeepsNewestFrameAndSkipsIdleWithoutScreenshots() async {
        let capture = Fixture()
        let initial = await capture.poll(size)
        XCTAssertEqual(initial, .unchanged)
        await capture.source.waitForStart()
        capture.source.output.receive(status: .complete, size: size) { Data([1]) }
        capture.source.output.receive(status: .complete, size: size) { Data([2]) }
        capture.source.output.receive(status: .idle, size: size) {
            XCTFail("Idle frames must not read pixels")
            return Data([3])
        }
        let newest = await capture.poll(size)
        let idle = await capture.poll(size)
        let refresh = await capture.poll(size, refresh: true)
        XCTAssertEqual(newest, .frame(Data([2])))
        XCTAssertEqual(idle, .unchanged)
        XCTAssertEqual(refresh, newest)
        XCTAssertEqual(capture.sourceCount, 1)
        XCTAssertEqual(capture.screenshots, 0)
    }

    func testResizeUpdatesExistingStreamAndDropsOldSizeFrames() async {
        let capture = Fixture()
        _ = await capture.poll(size)
        await capture.source.waitForStart()
        capture.source.output.receive(status: .complete, size: size) { Data([1]) }
        let resized = WindowCaptureSize(width: 3, height: 2)
        let during = await capture.poll(resized)
        XCTAssertEqual(during, .unchanged)
        await capture.source.waitForResize()
        capture.source.output.receive(status: .complete, size: size) { Data([1]) }
        let old = await capture.poll(resized, refresh: true)
        capture.source.output.receive(status: .complete, size: resized) { Data([2]) }
        let new = await capture.poll(resized)
        XCTAssertEqual(old, .unchanged)
        XCTAssertEqual(new, .frame(Data([2])))
        XCTAssertEqual(capture.source.resizes, [resized])
        XCTAssertEqual(capture.sourceCount, 1)
    }

    func testStopOnWindowRemovalAndStopSharing() async {
        let pool = WindowCapturePool()
        let first = Fixture(pool: pool, window: 1)
        let second = Fixture(pool: pool, window: 2)
        _ = await first.poll(size)
        _ = await second.poll(size)
        await first.source.waitForStart()
        await second.source.waitForStart()
        pool.retain(windows: [2])
        await first.source.waitForStop()
        XCTAssertFalse(second.source.stopped)
        pool.retain(windows: [])
        await second.source.waitForStop()
        XCTAssertTrue(first.source.stopped)
        XCTAssertTrue(second.source.stopped)
    }

    func testStreamFailureStopsStreamAndFallsBackToScreenshot() async {
        let capture = Fixture()
        _ = await capture.poll(size)
        await capture.source.waitForStart()
        capture.source.failed = true
        let fallback = await capture.poll(size)
        XCTAssertEqual(fallback, .frame(Data([9])))
        XCTAssertTrue(capture.source.stopped)
        XCTAssertEqual(capture.screenshots, 1)
        XCTAssertEqual(capture.sourceCount, 1)
    }

    func testFailedStreamRetriesWithFreshSourceAfterCooldown() async {
        var clock = ContinuousClock.now
        let pool = WindowCapturePool(now: { clock })
        let first = Fixture(pool: pool)
        _ = await first.poll(size)
        await first.source.waitForStart()
        first.source.failed = true
        _ = await first.poll(size)
        let next = Fixture(pool: pool)
        let fallback = await next.poll(size)
        XCTAssertEqual(fallback, .frame(Data([9])))
        XCTAssertEqual(next.sourceCount, 0)
        clock = clock.advanced(by: .seconds(1))
        _ = await next.poll(size)
        await next.source.waitForStart()
        XCTAssertEqual(next.sourceCount, 1)
        XCTAssertEqual(next.screenshots, 1)
        pool.stop(window: 1)
        await next.source.waitForStop()
    }

    func testCaptureTimingUsesVariableIntervalsAndMonotonicRefresh() {
        var timing = VideoToolboxCodec.CaptureTiming()
        let start = timing.advance(500_000)
        let frame = timing.advance(533_333)
        XCTAssertEqual(frame.pts.value - start.pts.value, 33_333)
        XCTAssertEqual(frame.duration.value, 33_333)
        XCTAssertGreaterThan(timing.advance(533_333).pts.value, frame.pts.value)
        XCTAssertGreaterThan(timing.advance(500_000).pts.value, frame.pts.value)
    }

    func testAudioReaderInvalidatesOnPeerOrPolicyChange() {
        let reader = HostAudioReader()
        let request = Data([1, 2])
        reader.authorize(request, outputs: [:])
        XCTAssertEqual(reader.read(request), Data())
        XCTAssertNil(reader.read(Data([1, 3])))
        reader.invalidate()
        XCTAssertNil(reader.read(request))
    }

    func testPaddedBGRAConvertsToPackedRGBAWithDimensions() throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 1, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        let pixels: [UInt8] = [10, 20, 30, 40, 50, 60, 70, 80]
        pixels.withUnsafeBytes { CVPixelBufferGetBaseAddress(buffer)?.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        XCTAssertEqual(WindowStreamOutput.rgba(buffer, size: size),
                       Data([0, 0, 0, 2, 0, 0, 0, 1, 30, 20, 10, 40, 70, 60, 50, 80]))
    }

    @MainActor
    private final class Fixture {
        let source = Source()
        let pool: WindowCapturePool
        let window: UInt64
        var sourceCount = 0
        var screenshots = 0

        init(pool: WindowCapturePool? = nil, window: UInt64 = 1) {
            self.pool = pool ?? WindowCapturePool()
            self.window = window
        }

        func poll(_ size: WindowCaptureSize, refresh: Bool = false) async -> WindowCaptureFrame {
            await pool.frame(window: window, size: size, refresh: refresh, makeSource: {
                sourceCount += 1
                return source
            }, screenshot: {
                screenshots += 1
                return Data([9])
            })
        }
    }

    @MainActor
    private final class Source: WindowFrameSource {
        let output = WindowStreamOutput()
        let started = XCTestExpectation(description: "started")
        let resized = XCTestExpectation(description: "resized")
        let finished = XCTestExpectation(description: "stopped")
        var resizes: [WindowCaptureSize] = []
        var stopped = false
        var failed = false

        func start(size: WindowCaptureSize) async throws {
            output.expect(size)
            started.fulfill()
        }

        func resize(to size: WindowCaptureSize) async throws {
            output.expect(size)
            resizes.append(size)
            resized.fulfill()
        }

        func stop() async {
            stopped = true
            output.clear()
            finished.fulfill()
        }

        func frame(refresh: Bool, bitratePercent: Int) -> WindowCaptureFrame { failed ? .failed : output.frame(refresh: refresh) }
        func waitForStart() async {
            let result = await XCTWaiter.fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(result, .completed)
        }

        func waitForResize() async {
            let result = await XCTWaiter.fulfillment(of: [resized], timeout: 2)
            XCTAssertEqual(result, .completed)
        }

        func waitForStop() async {
            let result = await XCTWaiter.fulfillment(of: [finished], timeout: 2)
            XCTAssertEqual(result, .completed)
        }
    }
}
