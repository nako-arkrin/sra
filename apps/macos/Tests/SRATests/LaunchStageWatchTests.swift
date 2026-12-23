import XCTest
@testable import SRA

final class LaunchStageWatchTests: XCTestCase {
    @MainActor
    private func makePopover() -> RemoteWindow {
        let surface = RemoteSurface(window: .init(value: 2), app: nil, title: "Popup",
                                    bounds: .init(x: 30, y: 50, width: 80, height: 48), parent: .init(value: 1))
        return RemoteWindow(surface: surface, deliver: { _ in XCTFail("Unexpected input") })
    }

    @MainActor
    func testPopoverSkipsLoadingAndWaitsForPaintAfterReconnect() async throws {
        let child = makePopover()
        let canvas = try XCTUnwrap(child.window?.contentView as? RemoteCanvas)
        XCTAssertTrue(child.isWaitingForFrame)
        XCTAssertFalse(canvas.showsWaitingForFrame)
        XCTAssertNil(canvas.indicator.superview)
        XCTAssertFalse(child.acceptsRemoteInteraction)
        XCTAssertEqual(canvas.layer?.cornerRadius, 0)
        child.showFrameFailure { XCTFail("Unexpected retry") }
        XCTAssertFalse(canvas.indicator.failed)
        var count = 0
        child.firstFrameReady = { count += 1 }
        var pixels = Data(repeating: 255, count: 80 * 48 * 4)
        child.display(pixels, width: 80, height: 48)
        XCTAssertEqual(count, 0)
        pixels[0...3] = Data(count: 4)
        pixels[4] = 0
        child.display(pixels, width: 80, height: 48)
        XCTAssertEqual(count, 1)
        XCTAssertTrue(child.acceptsRemoteInteraction)
        child.setReconnecting(true)
        child.showInterruption { XCTFail("Unexpected retry") }
        XCTAssertFalse(canvas.indicator.interrupted)
        child.display(pixels, width: 80, height: 48)
        child.setReconnecting(false)
        try await Task.sleep(for: .milliseconds(115))
        XCTAssertFalse(child.acceptsRemoteInteraction)
        XCTAssertFalse(canvas.showsWaitingForFrame)
        XCTAssertEqual(count, 1)
        child.display(pixels, width: 80, height: 48)
        XCTAssertEqual(count, 2)
    }

    @MainActor
    func testPopoverAttachesOnlyAfterBothFramesAndDetachesOnInterruption() throws {
        let surface = RemoteSurface(window: .init(value: 1), app: nil, title: "Parent",
                                    bounds: .init(x: 0, y: 0, width: 400, height: 300))
        let parent = RemoteWindow(surface: surface, deliver: { _ in })
        let child = makePopover()
        let window = try XCTUnwrap(parent.window)
        let popup = try XCTUnwrap(child.window)
        for w in [window, popup] {
            w.alphaValue = 0
            w.ignoresMouseEvents = true
        }
        window.orderFront(nil)
        defer {
            child.hideChild()
            window.orderOut(nil)
        }
        XCTAssertTrue(window.isVisible)
        var pixels = Data(repeating: 120, count: 16)
        child.display(pixels, width: 2, height: 2)
        XCTAssertTrue(child.isWaitingForFrame, "Premultiplied translucent white is still blank")
        pixels[3] = 255
        child.display(pixels, width: 2, height: 2)
        XCTAssertTrue(child.acceptsRemoteInteraction)
        XCTAssertFalse(child.presentChildIfReady(on: parent))
        XCTAssertNil(popup.parent)
        parent.display(pixels, width: 2, height: 2)
        XCTAssertTrue(child.presentChildIfReady(on: parent))
        XCTAssertTrue(popup.parent === window)
        XCTAssertFalse(child.presentChildIfReady(on: parent))
        child.setReconnecting(true)
        XCTAssertNil(popup.parent)
        XCTAssertFalse(popup.isVisible)
        child.setReconnecting(false)
        XCTAssertFalse(child.presentChildIfReady(on: parent))
    }

    @MainActor
    func testSmallPopoverTracksLetterboxedPictureWithoutMainWindowMinimumSize() throws {
        let surface = RemoteSurface(window: .init(value: 1), app: nil, title: "Parent",
                                    bounds: .init(x: 0, y: 0, width: 800, height: 400))
        let parent = RemoteWindow(surface: surface, deliver: { _ in })
        let window = try XCTUnwrap(parent.window)
        window.setContentSize(NSSize(width: 400, height: 400))
        window.center()
        parent.display(Data(repeating: 255, count: 8 * 4 * 4), width: 8, height: 4)
        let child = makePopover()
        child.resize(.init(width: 100, height: 60))
        let popup = try XCTUnwrap(child.window)
        XCTAssertEqual(popup.frame.size, NSSize(width: 100, height: 60))
        child.positionRelative(to: parent)
        XCTAssertEqual(popup.frame.size, NSSize(width: 50, height: 30))
        XCTAssertEqual(popup.frame.minX, window.frame.minX + 15, accuracy: 1)
        XCTAssertEqual(popup.frame.maxY, window.frame.maxY - 125, accuracy: 1)
        XCTAssertFalse(popup.isVisible)
    }

    @MainActor
    func testBlankPopoverHasDeadlineAndClosingCancelsIt() async throws {
        let white = Data(repeating: 255, count: 80 * 48 * 4)
        let closed = makePopover()
        closed.display(white, width: 80, height: 48)
        closed.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        let child = makePopover()
        let ready = expectation(description: "White content is eventually presented")
        child.firstFrameReady = { ready.fulfill() }
        child.display(white, width: 80, height: 48)
        XCTAssertFalse(child.acceptsRemoteInteraction)
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertTrue(child.acceptsRemoteInteraction)
        XCTAssertTrue(closed.isWaitingForFrame)
    }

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
    func testChineseVirtualDisplayLaunchRejections() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = try XCTUnwrap(Bundle(url: root.appendingPathComponent("Resources/zh-Hans.lproj")))
        XCTAssertEqual(CoreSession.windowRejection("virtual_display_unavailable", bundle: bundle),
                       "主机无法创建独立虚拟显示器，应用未在实体显示器上打开。")
        XCTAssertEqual(CoreSession.windowRejection("virtual_display_accessibility_denied", bundle: bundle),
                       "主机未授权辅助功能，无法将窗口放到虚拟显示器上；应用未在实体显示器上打开。")
        XCTAssertTrue(CoreSession.windowRejection("existing_window_access_required", bundle: bundle)
            .contains("允许访问已打开的窗口"))
    }

    @MainActor
    func testWaitingReconnectAndTimeoutNeverReplayInteraction() throws {
        let surface = RemoteSurface(window: .init(value: (10 << 32) | 7), app: nil,
                                    title: "Test", bounds: .init(width: 400, height: 300))
        var input: [RemoteInput] = []
        var resize: [RemoteSurface.Bounds] = []
        let controller = RemoteWindow(surface: surface, deliver: { input.append($0) },
                                      onDropFiles: { _ in XCTFail("Unexpected drop") },
                                      requestResize: { bounds, _ in resize.append(bounds) })
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView as? RemoteCanvas)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .init(x: 100, y: 150),
                                                    modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let start = Notification(name: NSWindow.willStartLiveResizeNotification)
        let end = Notification(name: NSWindow.didEndLiveResizeNotification)
        func tryInteraction() {
            XCTAssertFalse(canvas.acceptsFileDrops)
            canvas.mouseDown(with: click)
            controller.windowWillStartLiveResize(start)
            window.setContentSize(.init(width: 480, height: 360))
            controller.windowDidEndLiveResize(end)
            XCTAssertTrue(input.isEmpty)
            XCTAssertTrue(resize.isEmpty)
        }

        XCTAssertTrue(canvas.showsWaitingForFrame)
        tryInteraction()
        controller.setReconnecting(true)
        XCTAssertTrue(canvas.showsWaitingForFrame)
        tryInteraction()
        controller.setReconnecting(false)
        XCTAssertTrue(canvas.showsWaitingForFrame)
        tryInteraction()

        var watch = LaunchStageWatch()
        let token = watch.found(window: surface.id, instance: 10)
        var timedOut = false
        watch.reportFrameTimeout(window: surface.id, token: token) { timedOut = true }
        XCTAssertTrue(timedOut)
        XCTAssertTrue(watch.isWaiting(for: surface.id))
        XCTAssertTrue(canvas.showsWaitingForFrame)
        tryInteraction()

        controller.display(Data(count: 400 * 300 * 4), width: 400, height: 300)
        XCTAssertTrue(watch.end(window: surface.id))
        XCTAssertFalse(watch.isWaiting(for: surface.id))
        XCTAssertFalse(canvas.showsWaitingForFrame)
        XCTAssertTrue(canvas.acceptsFileDrops)
        XCTAssertTrue(input.isEmpty)
        XCTAssertTrue(resize.isEmpty)
        canvas.mouseDown(with: click)
        XCTAssertEqual(input.count, 1)
        controller.windowWillStartLiveResize(start)
        window.setContentSize(.init(width: 500, height: 375))
        controller.windowDidEndLiveResize(end)
        XCTAssertFalse(resize.isEmpty)
    }

    @MainActor
    func testRemoteWindowShowsWaitingPlaceholderAndBlocksInputUntilFirstValidFrame() throws {
        var delivered: [RemoteInput] = []
        let surface = RemoteSurface(window: WireID(value: 11), app: WireID(value: "app.test"),
                                    title: "Test", bounds: .init(width: 400, height: 300))
        let preview = Data(repeating: 160, count: WallpaperPreview.byteCount)
        let window = RemoteWindow(surface: surface, wallpaper: preview, deliver: { delivered.append($0) })
        let canvas = try XCTUnwrap(window.window?.contentView as? RemoteCanvas)
        XCTAssertTrue(window.isWaitingForFrame)
        canvas.layoutSubtreeIfNeeded()
        let indicator = try XCTUnwrap(canvas.subviews.compactMap { $0 as? WaitingFrameIndicator }.first)
        XCTAssertEqual(indicator.frame, canvas.bounds)
        let layers = try XCTUnwrap(indicator.layer?.sublayers)
        XCTAssertNotNil(layers.first?.sublayers?.first?.contents)
        let scan = indicator.subviews.compactMap { $0.layer?.mask }.first
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertNotNil(scan?.animation(forKey: "scan"))
        }
        var retries = 0
        window.showFrameFailure { retries += 1 }
        XCTAssertTrue(indicator.failed)
        let retry = try XCTUnwrap(indicator.subviews.compactMap { $0 as? NSButton }.first)
        retry.performClick(nil)
        XCTAssertEqual(retries, 1)
        XCTAssertFalse(indicator.failed)

        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 100, y: 100),
                                                     modifierFlags: [], timestamp: 1, windowNumber: 0,
                                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        canvas.mouseDown(with: click)
        XCTAssertTrue(delivered.isEmpty)

        // Malformed frame must keep the waiting placeholder visible and input blocked.
        window.display(Data([0, 1, 2]), width: 2, height: 2)
        XCTAssertTrue(window.isWaitingForFrame)
        canvas.mouseDown(with: click)
        XCTAssertTrue(delivered.isEmpty)

        // First valid RGBA frame dismisses the waiting placeholder and allows input.
        let validFrame = Data(repeating: 255, count: 2 * 2 * 4)
        window.display(validFrame, width: 2, height: 2)
        XCTAssertFalse(window.isWaitingForFrame)
        XCTAssertTrue(indicator.isHidden)
        XCTAssertNil(scan?.animation(forKey: "scan"))
        canvas.mouseDown(with: click)
        XCTAssertEqual(delivered.count, 1)
    }

    @MainActor
    func testOnlyFirstMainWindowClaimsEntryAndLabelsUseRemoteNames() throws {
        var transition = FirstWindowTransition()
        XCTAssertFalse(transition.claim(isChild: true))
        XCTAssertTrue(transition.claim(isChild: false))
        XCTAssertFalse(transition.claim(isChild: false))
        XCTAssertFalse(transition.claim(isChild: true))
        XCTAssertNil(MacDeviceModel.validated("../Mac16,10"))
        XCTAssertEqual(MacDeviceModel.validated("Mac16,10"), "Mac16,10")
        let view = WaitingFrameIndicator(preview: nil, name: "Office Mac", model: "Mac16,10", appName: "Maps")
        view.frame = NSRect(x: 0, y: 0, width: 440, height: 340)
        view.show(true)
        view.layoutSubtreeIfNeeded()
        let labels = view.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
        let caption = try XCTUnwrap(labels.first { $0.stringValue == "Office Mac" })
        let app = try XCTUnwrap(labels.first { $0.stringValue == "Maps" })
        XCTAssertGreaterThan(caption.frame.midY, app.frame.midY)
        XCTAssertGreaterThan(try XCTUnwrap(app.font).pointSize, try XCTUnwrap(caption.font).pointSize)
        view.fail("Timeout") {}
        XCTAssertNotNil(view.subviews.compactMap { $0 as? NSImageView }.first?.image)
    }

    @MainActor
    func testInterruptionUsesExistingWindowAndRecovers() throws {
        let surface = RemoteSurface(window: .init(value: 12), app: nil, title: "Maps",
                                    bounds: .init(width: 480, height: 360))
        let window = RemoteWindow(surface: surface, hostName: "Office Mac", appName: "Maps", deliver: { _ in })
        let canvas = try XCTUnwrap(window.window?.contentView as? RemoteCanvas)
        window.display(Data(count: 16), width: 2, height: 2)
        window.setReconnecting(true)
        let indicator = canvas.indicator
        let button = try XCTUnwrap(indicator.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertTrue(indicator.interrupted)
        XCTAssertFalse(canvas.acceptsRemoteInteraction)
        XCTAssertTrue(button.isHidden)
        XCTAssertNotNil(indicator.subviews.compactMap { $0 as? NSImageView }.first?.image)
        var attempts = 0
        window.showInterruption { attempts += 1 }
        XCTAssertFalse(button.isHidden)
        button.performClick(nil)
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(button.isHidden)
        XCTAssertTrue(indicator.interrupted)
        window.setReconnecting(false)
        XCTAssertTrue(indicator.isHidden)
        XCTAssertTrue(canvas.acceptsRemoteInteraction)
    }

    @MainActor
    func testFirstFrameRestoresCenteredSizeWithoutRemoteResize() throws {
        let frame = NSRect(x: 30, y: 40, width: 600, height: 400)
        let loading = FirstWindowTransition.loadingFrame(for: frame)
        XCTAssertEqual(loading.width, 564)
        XCTAssertEqual(loading.midX, frame.midX)
        XCTAssertEqual(loading.midY, frame.midY)
        let surface = RemoteSurface(window: .init(value: 4), app: nil, title: "Video",
                                    bounds: .init(width: 600, height: 400))
        let controller = RemoteWindow(surface: surface, animateEntry: true, deliver: { _ in },
                                      requestResize: { _, _ in XCTFail("Local animation sent a resize") })
        let window = try XCTUnwrap(controller.window)
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        controller.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertEqual(window.frame.width, loading.width, accuracy: 1)
        }
        controller.display(Data(count: 600 * 400 * 4), width: 600, height: 400)
        XCTAssertEqual(window.frame.width, 600, accuracy: 1)
        XCTAssertEqual(window.frame.midX, center.x, accuracy: 1)
        XCTAssertEqual(window.frame.midY, center.y, accuracy: 1)
    }

    @MainActor
    func testRapidDragKeepsFinalPositionBeforeRelease() throws {
        var sent: [RemoteInput] = []
        let canvas = RemoteCanvas(id: 1, deliver: { sent.append($0) })
        canvas.frame = CGRect(x: 0, y: 0, width: 500, height: 400)
        func mouse(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 100), modifierFlags: [],
                                            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                            clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try mouse(.leftMouseDown, x: 10))
        XCTAssertFalse(canvas.allowsContextPoll)
        for x in 20...100 { canvas.mouseDragged(with: try mouse(.leftMouseDragged, x: CGFloat(x))) }
        canvas.mouseUp(with: try mouse(.leftMouseUp, x: 110))
        XCTAssertTrue(canvas.allowsContextPoll)
        let points = sent.compactMap { $0.event.pointer }
        XCTAssertLessThan(points.count, 83)
        XCTAssertEqual(points.first?.buttons, 1)
        XCTAssertEqual(points.dropLast().last?.x, 0.2)
        XCTAssertEqual(points.last?.buttons, 0)
        XCTAssertEqual(points.last?.x, 0.22)
    }

    @MainActor
    func testLateWallpaperUpdatesAnOpenWindowAndReconnection() throws {
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 12), app: nil, title: "Maps",
                                    bounds: .init(width: 480, height: 360))
        let window = RemoteWindow(surface: surface, deliver: { _ in })
        defer { window.close() }
        let canvas = try XCTUnwrap(window.window?.contentView as? RemoteCanvas)
        let background = try XCTUnwrap(canvas.indicator.layer?.sublayers?.first)
        let wallpaper = try XCTUnwrap(background.sublayers?.first)
        XCTAssertNil(wallpaper.contents)
        window.updateWallpaper(Data(repeating: 100, count: WallpaperPreview.byteCount))
        XCTAssertNotNil(wallpaper.contents)
        window.updateWallpaper(Data())
        XCTAssertNotNil(wallpaper.contents)
        window.setReconnecting(true)
        XCTAssertFalse(background.isHidden)
        window.showInterruption {}
        XCTAssertTrue(background.isHidden)
    }

    func testWallpaperFallbackRejectsUnrelatedWindowsAndOtherScreens() {
        let frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let level = Int(CGWindowLevelForKey(.desktopWindow)) - 2
        let agent = "com.apple.wallpaper.agent"
        XCTAssertTrue(WallpaperPreview.isWallpaper(bundle: agent, layer: level, frame: frame, display: frame))
        XCTAssertFalse(WallpaperPreview.isWallpaper(bundle: "com.apple.finder", layer: level, frame: frame, display: frame))
        XCTAssertFalse(WallpaperPreview.isWallpaper(bundle: agent, layer: 0, frame: frame, display: frame))
        XCTAssertFalse(WallpaperPreview.isWallpaper(bundle: agent, layer: level, frame: frame.offsetBy(dx: 1920, dy: 0), display: frame))
    }

    func testWallpaperPreviewIsBoundedAndBlursBeforeTransmission() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 20, bitsPerComponent: 8,
                                               bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 20))
        let data = try XCTUnwrap(WallpaperPreview.blur(try XCTUnwrap(context.makeImage())))
        XCTAssertEqual(data.count, 2560)
        XCTAssertGreaterThan(data[16 * 4], data[31 * 4])
        XCTAssertLessThan(data[16 * 4], data[0])
        let wire = data.map { NSNumber(value: $0) }
        XCTAssertEqual(WallpaperPreview.decode(wire), data)
        XCTAssertNil(WallpaperPreview.decode(wire + [0]))
        XCTAssertNil(WallpaperPreview.decode([NSNumber(value: 256)] + wire.dropFirst()))
        XCTAssertNil(WallpaperPreview.image(Data()))
        let image = try XCTUnwrap(WallpaperPreview.image(data))
        XCTAssertEqual(image.width, 32)
        XCTAssertEqual(image.height, 20)
    }

    func testMissingWindowGraceDoesNotExtendOrSurviveRevocation() {
        var grace = MacHostBackend.WindowGrace<String>()
        let start = ContinuousClock.now
        func snapshot(_ ms: Int, previous: [UInt64: String] = [:], visible: Bool = false,
                      allowed: Bool = true) -> [String] {
            grace.reconcile(previous: previous, current: visible ? [1] : [],
                            now: start.advanced(by: .milliseconds(ms))) { _ in allowed }
        }
        XCTAssertEqual(snapshot(0, previous: [1: "app"]), ["app"])
        XCTAssertEqual(snapshot(179), ["app"])
        XCTAssertTrue(snapshot(180, visible: true).isEmpty)
        XCTAssertTrue(snapshot(190).isEmpty)
        XCTAssertEqual(snapshot(200, previous: [1: "app"]), ["app"])
        XCTAssertEqual(snapshot(499), ["app"])
        XCTAssertTrue(snapshot(500).isEmpty)
        XCTAssertEqual(snapshot(600, previous: [1: "app"]), ["app"])
        XCTAssertTrue(snapshot(601, allowed: false).isEmpty)
        XCTAssertTrue(snapshot(602).isEmpty)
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
