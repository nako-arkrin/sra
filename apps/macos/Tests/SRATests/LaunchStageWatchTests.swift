import XCTest
@testable import SRA

final class LaunchStageWatchTests: XCTestCase {
    func testWindowSatisfiesOnlyItsOwnLaunchAndFirstFrameSettlesWindow() {
        var watch = LaunchStageWatch()
        let first = watch.launched(1)
        let second = watch.launched(2)
        let frame = watch.found(window: 30, instance: 2)
        XCTAssertFalse(watch.missingWindow(instance: 2, token: second))
        XCTAssertTrue(watch.missingWindow(instance: 1, token: first))
        XCTAssertFalse(watch.missingWindow(instance: 1, token: first))
        XCTAssertTrue(watch.missingFrame(window: 30, token: frame))
        XCTAssertTrue(watch.end(window: 30))
        XCTAssertFalse(watch.missingFrame(window: 30, token: frame))
    }

    func testLateWindowAndStaleDeadlineCannotCancelNewWait() {
        var watch = LaunchStageWatch()
        let launch = watch.launched(1)
        XCTAssertTrue(watch.missingWindow(instance: 1, token: launch))
        let old = watch.found(window: 30, instance: 1)
        XCTAssertTrue(watch.end(window: 30))
        let replacement = watch.found(window: 30, instance: 1)
        XCTAssertFalse(watch.missingFrame(window: 30, token: old))
        XCTAssertTrue(watch.missingFrame(window: 30, token: replacement))
        watch = LaunchStageWatch()
        XCTAssertFalse(watch.missingFrame(window: 30, token: replacement))
    }

    @MainActor
    func testChineseInputReason() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = try XCTUnwrap(Bundle(url: root.appendingPathComponent("Resources/zh-Hans.lproj")))
        XCTAssertEqual(CoreSession.windowRejection("input_target_unavailable:focus_not_confirmed", bundle: bundle),
                       "未发送输入：主机提起目标窗口后未能确认焦点。")
        XCTAssertEqual(bundle.localizedString(forKey: "The app opened on the Host, but no shareable window was found.", value: nil, table: nil),
                       "应用已在主机打开，但没有找到可共享的窗口")
        XCTAssertEqual(bundle.localizedString(forKey: "A window was found, but no picture has arrived yet.", value: nil, table: nil),
                       "已找到窗口，但还没收到画面")
        XCTAssertEqual(RemoteCanvas.waitingForFrameText(bundle: bundle), "等待画面")
    }

    func testFirstFrameResyncScheduleSumsToFrameTimeout() {
        let total = LaunchStageWatch.firstFrameResyncDelays.reduce(.zero, +)
            + LaunchStageWatch.firstFrameTimeoutRemainder
        XCTAssertEqual(total, LaunchStageWatch.frameTimeout)
        XCTAssertEqual(LaunchStageWatch.firstFrameResyncDelays.count, 2)
    }

    @MainActor
    func testRemoteWindowShowsWaitingPlaceholderUntilFirstValidFrame() {
        let surface = RemoteSurface(window: WireID(value: 11), app: WireID(value: "app.test"),
                                    title: "Test", bounds: .init(width: 400, height: 300))
        let window = RemoteWindow(surface: surface, deliver: { _ in })
        XCTAssertTrue(window.isWaitingForFrame)

        // Malformed frame must keep the waiting placeholder visible.
        window.display(Data([0, 1, 2]), width: 2, height: 2)
        XCTAssertTrue(window.isWaitingForFrame)

        // First valid RGBA frame dismisses the waiting placeholder.
        let validFrame = Data(repeating: 255, count: 2 * 2 * 4)
        window.display(validFrame, width: 2, height: 2)
        XCTAssertFalse(window.isWaitingForFrame)
    }

    func testWindowCandidateFilterAcceptsActiveOffscreenWindowButRejectsInactiveOrSmall() {
        let normal = CGRect(x: 0, y: 0, width: 640, height: 480)
        XCTAssertNil(MacHostBackend.windowCandidateRejection(layer: 0, frame: normal, onScreen: true, active: true))
        XCTAssertNil(MacHostBackend.windowCandidateRejection(layer: 0, frame: normal, onScreen: true, active: false))
        XCTAssertNil(MacHostBackend.windowCandidateRejection(layer: 0, frame: normal, onScreen: false, active: true))
        XCTAssertEqual(MacHostBackend.windowCandidateRejection(layer: 0, frame: normal, onScreen: false, active: false),
                       "offscreen_inactive")
        XCTAssertEqual(MacHostBackend.windowCandidateRejection(layer: 1, frame: normal, onScreen: true, active: true),
                       "layer")
        XCTAssertEqual(MacHostBackend.windowCandidateRejection(layer: 0, frame: CGRect(x: 0, y: 0, width: 99, height: 60),
                                                               onScreen: true, active: true),
                       "size")
    }
}
