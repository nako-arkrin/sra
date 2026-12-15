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
    }
}
