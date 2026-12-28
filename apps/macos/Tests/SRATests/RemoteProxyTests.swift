#if DEBUG
import AppKit
import XCTest
@testable import SRA

final class RemoteProxyTests: XCTestCase {
    @MainActor
    func testMenuActionCanRaiseButRequiresConfirmedWindowFocus() {
        XCTAssertTrue(MacHostBackend.canRaiseForInput(.init(menuAction: "item"), previousButtons: 0))
        XCTAssertFalse(MacHostBackend.canRaiseForInput(.init(key: .init(usage: 4, pressed: true)), previousButtons: 0))
        var calls: [String] = []
        func raise() -> Bool { calls.append("raise"); return true }
        XCTAssertFalse(MacHostBackend.raiseAndConfirmFocus(raise: raise, focused: {
            calls.append("verify")
            return false
        }))
        XCTAssertEqual(calls, ["raise", "verify"])
        XCTAssertTrue(MacHostBackend.raiseAndConfirmFocus(raise: raise, focused: { true }))
    }

    @MainActor
    func testAsyncRaiseConfirmsDelayedFocusAndAbortsOnInterruption() async {
        var checks = 0
        let confirmed = await MacHostBackend.raiseAndConfirmFocusAsync(
            attempts: 4,
            delay: .milliseconds(1),
            raise: { true },
            focused: {
                checks += 1
                return checks >= 3
            }
        )
        XCTAssertTrue(confirmed)
        XCTAssertEqual(checks, 3)

        var abortedChecks = 0
        let aborted = await MacHostBackend.raiseAndConfirmFocusAsync(
            attempts: 6,
            delay: .milliseconds(1),
            shouldAbort: { abortedChecks >= 1 },
            raise: { true },
            focused: {
                abortedChecks += 1
                return false
            }
        )
        XCTAssertFalse(aborted)
        XCTAssertEqual(abortedChecks, 1)
    }

    @MainActor
    func testNativeMenuPreservesAppMenuAndRoutesOnlyCurrentEnabledItems() throws {
        let edit = RemoteWindowContext.Item(id: "edit", title: "Edit", enabled: true, checked: false,
                                            shortcut: "", modifiers: 0, children: [
            .init(id: "paste", title: "Paste", enabled: true, checked: true, shortcut: "v", modifiers: 8, children: []),
            .init(id: "undo", title: "Undo", enabled: false, checked: false, shortcut: "z", modifiers: 8, children: [])
        ])
        let app = NSMenuItem()
        var events: [RemoteInput] = []
        let bar = RemoteMenuBar(applicationItem: app) { events.append($0) }
        bar.update(window: 4, items: [edit])
        XCTAssertTrue(bar.menu.item(at: 0) === app)
        let submenu = try XCTUnwrap(bar.menu.item(at: 1)?.submenu)
        let paste = try XCTUnwrap(submenu.item(at: 0))
        XCTAssertEqual(paste.state, .on)
        XCTAssertEqual(paste.keyEquivalent, "v")
        XCTAssertEqual(paste.keyEquivalentModifierMask, .command)
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                    timestamp: 0, windowNumber: 0, context: nil, characters: "v",
                                                    charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
        XCTAssertFalse(bar.menu.performKeyEquivalent(with: shortcut))
        XCTAssertTrue(events.isEmpty)
        let undo = try XCTUnwrap(submenu.item(at: 1))
        XCTAssertFalse(undo.isEnabled)
        bar.selectItem(undo)
        bar.selectItem(paste)
        bar.update(window: 5, items: [edit])
        bar.selectItem(paste)
        XCTAssertEqual(events, [.init(window: .init(value: 4), modifiers: 0, event: .init(menuAction: "paste"))])
    }

    @MainActor
    func testCompositionCommitsUnicodeWithoutForwardingMarkedTextOrReplacingShortcuts() throws {
        var events: [RemoteInput] = []
        let canvas = RemoteCanvas(id: 7, localIME: true) { events.append($0) }
        let replacement = NSRange(location: NSNotFound, length: 0)
        let letter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: 0, windowNumber: 0, context: nil, characters: "b",
                                                  charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        canvas.keyDown(with: letter)
        canvas.keyUp(with: letter)
        XCTAssertEqual(events.compactMap(\.event.key), [.init(usage: 5, pressed: true), .init(usage: 5, pressed: false)])
        canvas.insertText("中文", replacementRange: replacement)
        XCTAssertEqual(events.count, 2)
        events.removeAll()
        canvas.editableText = true
        canvas.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: replacement)
        XCTAssertTrue(canvas.hasMarkedText())
        XCTAssertEqual(canvas.markedRange(), NSRange(location: 0, length: 5))
        XCTAssertTrue(events.isEmpty)
        canvas.insertText("中文", replacementRange: replacement)
        XCTAssertFalse(canvas.hasMarkedText())
        XCTAssertEqual(events.first?.event.textInsert, .init(text: "中文", macKeyCode: nil))

        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                    timestamp: 0, windowNumber: 0, context: nil, characters: "s",
                                                    charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
        XCTAssertTrue(canvas.performKeyEquivalent(with: shortcut))
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events.dropFirst().map(\.modifiers), [8, 8])
        XCTAssertEqual(events.dropFirst().compactMap(\.event.key?.pressed), [true, false])
        XCTAssertTrue(events.dropFirst().allSatisfy { $0.event.textInsert == nil })

        canvas.setMarkedText("wen", selectedRange: NSRange(location: 3, length: 0), replacementRange: replacement)
        canvas.inputPaused = true
        XCTAssertFalse(canvas.hasMarkedText())
        canvas.setMarkedText("wen", selectedRange: NSRange(location: 3, length: 0), replacementRange: replacement)
        canvas.insertText("文", replacementRange: replacement)
        canvas.inputPaused = false
        XCTAssertFalse(canvas.hasMarkedText())
        XCTAssertEqual(events.count, 3)
    }

    @MainActor
    func testUnicodeEventUsesOriginatingKeyCode() throws {
        let source = try XCTUnwrap(HostLocalInput.makeRemoteSource())
        let events = MacHostBackend.unicodeEvents(Array("中文".utf16), keyCode: 36, source: source)
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [36, 36])
    }

    @MainActor
    func testDesktopSkipsCaretQueryAndAppNavigationDoesNotWaitForIt() throws {
        var events: [RemoteInput] = []
        var requests = 0
        let canvas = RemoteCanvas(id: 9, localIME: true) { events.append($0) }
        canvas.requestTextContext = { _ in requests += 1 }
        canvas.displayVideoImmediately = true
        canvas.refreshTextContext()
        XCTAssertTrue(canvas.editableText)
        XCTAssertEqual(requests, 0)
        canvas.displayVideoImmediately = false
        canvas.refreshTextContext()
        XCTAssertEqual(requests, 1)
        let arrow = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 123))
        canvas.keyDown(with: arrow)
        canvas.keyUp(with: arrow)
        XCTAssertEqual(events.compactMap(\.event.key).map(\.pressed), [true, false])
    }

    @MainActor
    func testClickHoldsKeyDownAndUpUntilMatchingContext() throws {
        var messages: [String] = []
        var events: [RemoteInput] = []
        var requests: [String] = []
        let canvas = RemoteCanvas(id: 9, localIME: true) { input in
            messages.append("input")
            events.append(input)
        }
        canvas.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let mouseDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 20, y: 20),
                                                         modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        canvas.mouseDown(with: mouseDown)
        messages.removeAll()
        events.removeAll()
        canvas.requestTextContext = { request in messages.append("refresh"); requests.append(request) }
        canvas.applyTextContext(editable: true, requestID: nil)
        let mouseUp = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: 20, y: 20),
                                                       modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        canvas.refreshTextContext()
        canvas.mouseUp(with: mouseUp)
        XCTAssertEqual(messages, ["refresh", "input", "refresh"])
        let letter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: 0, windowNumber: 0, context: nil, characters: "b",
                                                  charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        canvas.keyDown(with: letter)
        canvas.keyUp(with: letter)
        canvas.applyTextContext(editable: false, requestID: requests[0])
        canvas.applyTextContext(editable: false, requestID: nil)
        XCTAssertEqual(events.count, 1)
        canvas.applyTextContext(editable: false, requestID: requests[1])
        XCTAssertEqual(events.dropFirst().compactMap(\.event.key),
                       [.init(usage: 5, pressed: true), .init(usage: 5, pressed: false)])
        canvas.refreshTextContext()
        canvas.keyDown(with: letter)
        canvas.keyUp(with: letter)
        canvas.finishTextContext(requests[2])
        XCTAssertEqual(events.dropFirst().compactMap(\.event.key?.pressed), [true, false, true, false])
    }

    @MainActor
    func testNewMouseDownFlushesHeldKeysBeforeMovingTheRemoteCaret() throws {
        var sent: [RemoteInput] = []
        let canvas = RemoteCanvas(id: 1, localIME: true) { sent.append($0) }
        canvas.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        var requests: [String] = []
        canvas.requestTextContext = { requests.append($0) }
        canvas.refreshTextContext()
        let letter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                   timestamp: 0, windowNumber: 0, context: nil, characters: "b",
                                                   charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        canvas.keyDown(with: letter)
        canvas.keyUp(with: letter)
        XCTAssertTrue(sent.isEmpty)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 20, y: 20),
                                                     modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        canvas.mouseDown(with: click)
        XCTAssertEqual(sent.prefix(2).compactMap(\.event.key?.pressed), [true, false])
        XCTAssertEqual(sent.last?.event.pointer?.buttons, 1)
        canvas.refreshTextContext()
        canvas.applyTextContext(editable: true, requestID: requests.last)
        XCTAssertEqual(sent.count, 3)
    }

    @MainActor
    func testMouseDownCommitsMarkedTextBeforeMovingTheRemoteCaret() throws {
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown] {
            var sent: [RemoteInput] = []
            let canvas = RemoteCanvas(id: 1, localIME: true) { sent.append($0) }
            canvas.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
            canvas.editableText = true
            canvas.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: 20, y: 20),
                                                        modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            if type == .leftMouseDown {
                canvas.mouseDown(with: click)
            } else {
                canvas.rightMouseDown(with: click)
            }
            XCTAssertFalse(canvas.hasMarkedText())
            XCTAssertEqual(sent.count, 2)
            XCTAssertEqual(sent.first?.event.textInsert, .init(text: "中文", macKeyCode: nil))
            XCTAssertEqual(sent.last?.event.pointer?.buttons, type == .leftMouseDown ? 1 : 2)
        }
    }

    @MainActor
    func testCaretMapsThroughLetterboxedImageAndWindowScreenOrigin() {
        let caret = RemoteWindowContext.Caret(x: 0.25, y: 0.5, width: 0, height: 0.125)
        XCTAssertEqual(caret.inImage(CGRect(x: 20, y: 40, width: 200, height: 80)),
                       CGRect(x: 70, y: 70, width: 1, height: 10))
        let canvas = RemoteCanvas(id: 1, localIME: true) { _ in }
        let window = NSWindow(contentRect: CGRect(x: 100, y: 200, width: 200, height: 80),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = canvas
        canvas.caret = caret
        XCTAssertEqual(canvas.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil),
                       CGRect(x: 150, y: 230, width: 1, height: 10))
    }

    func testLocalInputUsesThreeSecondHIDIdleWindow() {
        var ages: [CGEventType: TimeInterval] = [.keyDown: 2.99]
        func active() -> Bool {
            HostLocalInput.isActive { state, type in
                XCTAssertEqual(state, .hidSystemState)
                return ages[type] ?? 100
            }
        }
        XCTAssertTrue(active())
        ages[.keyDown] = 3
        XCTAssertFalse(active())
        ages[.scrollWheel] = 0
        XCTAssertTrue(active())
        ages[.scrollWheel] = 3
        XCTAssertFalse(active())
    }

    func testSyntheticEventsUsePrivateStateNotCheckedByLocalDetector() throws {
        let source = try XCTUnwrap(HostLocalInput.makeRemoteSource())
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        XCTAssertEqual(event.getIntegerValueField(.eventSourceStateID), Int64(source.sourceStateID.rawValue))
        XCTAssertNotEqual(source.sourceStateID, .hidSystemState)
        XCTAssertFalse(HostLocalInput.isActive { state, _ in state == source.sourceStateID ? 0 : 3 })
    }

    @MainActor
    func testLocalTakeoverDragsHeldButtonOffControlBeforeReleasing() throws {
        let source = try XCTUnwrap(HostLocalInput.makeRemoteSource())
        let bounds = CGRect(x: 40, y: 70, width: 600, height: 400)
        let control = CGRect(x: 50, y: 80, width: 90, height: 30)
        let events = MacHostBackend.mouseCancellationEvents(source: source, buttons: 1,
                                                            bounds: bounds, windowID: 29)
        XCTAssertEqual(events.map(\.type), [.leftMouseDragged, .leftMouseUp])
        XCTAssertTrue(events.allSatisfy { !bounds.contains($0.location) && !control.contains($0.location) })
        XCTAssertTrue(events.allSatisfy {
            $0.getIntegerValueField(.eventSourceUserData) == HostLocalInput.syntheticTag
        })
        XCTAssertEqual(events.last?.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent), 29)
    }

    @MainActor
    func testNativeWindowIdentityRequiresMatchingProcessAndNonzeroID() {
        XCTAssertTrue(MacHostBackend.matchesWindowIdentity(pid: 5, id: 30, otherPID: 5, otherID: 30))
        XCTAssertFalse(MacHostBackend.matchesWindowIdentity(pid: 5, id: 30, otherPID: 5, otherID: 31))
        XCTAssertFalse(MacHostBackend.matchesWindowIdentity(pid: 5, id: 30, otherPID: 4, otherID: 30))
        XCTAssertFalse(MacHostBackend.matchesWindowIdentity(pid: 5, id: 0, otherPID: 5, otherID: 0))
    }

    @MainActor
    func testMissingAccessibilityWindowOnlyAllowsVerifiedUncoveredPoint() {
        func window(_ id: UInt32, _ x: CGFloat) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: 8,
             kCGWindowBounds as String: CGRect(x: x, y: 0, width: 300, height: 100).dictionaryRepresentation]
        }
        let list = [window(3, 100), window(2, 0)]
        XCTAssertTrue(MacHostBackend.hitMatches(pid: 8, id: 2, at: CGPoint(x: 20, y: 10), windows: list))
        XCTAssertFalse(MacHostBackend.hitMatches(pid: 8, id: 2, at: CGPoint(x: 120, y: 10), windows: list))
        XCTAssertFalse(MacHostBackend.hitMatches(pid: 7, id: 2, at: CGPoint(x: 20, y: 10), windows: list))
        XCTAssertFalse(MacHostBackend.hitMatches(pid: 8, id: 2, at: .zero, windows: []))
    }

    @MainActor
    func testDelayedFocusOnlyAcceptsPointerOnUncoveredPartOfLiveWindow() {
        let frame = CGRect(x: 1920, y: -200, width: 1000, height: 720)
        func info(_ pid: Int, _ id: Int, _ bounds: CGRect) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: id,
             kCGWindowBounds as String: bounds.dictionaryRepresentation]
        }
        let covered = CGRect(x: 2420, y: -200, width: 500, height: 720)
        let target = info(8, 2, frame)
        func point(_ x: Double, buttons: UInt32 = 1) -> RemoteInput.Event {
            .init(pointer: .init(x: x, y: 0.25, buttons: buttons))
        }
        func verified(_ event: RemoteInput.Event, _ list: [[String: Any]]) -> CGRect? {
            MacHostBackend.verifiedPointerBounds(event, pid: 8, id: 2, active: true, windows: list)
        }
        let windows = [info(8, 3, covered), target]
        XCTAssertEqual(verified(point(0.25), windows), frame)
        XCTAssertEqual(verified(point(0.25, buttons: 0), windows), frame)
        XCTAssertNil(verified(point(0.75), windows))
        XCTAssertNil(verified(point(0.75, buttons: 0), [info(9, 4, covered), target]))
        XCTAssertNil(verified(point(0.25), [info(9, 2, frame)]))
        XCTAssertNil(verified(point(0.25), []))
        XCTAssertNil(MacHostBackend.verifiedPointerBounds(point(0.25), pid: 8, id: 2, active: false, windows: windows))
    }

    @MainActor
    func testPointerVerificationCannotAuthorizeKeysTextMenusOrScroll() {
        let list: [[String: Any]] = [[kCGWindowNumber as String: 2, kCGWindowOwnerPID as String: 8,
                                     kCGWindowBounds as String: CGRect(x: 5, y: 7, width: 900, height: 600).dictionaryRepresentation]]
        let events: [RemoteInput.Event] = [
            .init(key: .init(usage: 4, pressed: true)), .init(text: "a"),
            .init(menuAction: "item"), .init(scroll: .init(dx: 5, dy: 0)),
            .init(pointer: .init(x: 0.5, y: 0.5, buttons: 1), text: "a")
        ]
        for event in events {
            XCTAssertNil(MacHostBackend.verifiedPointerBounds(event, pid: 8, id: 2, active: true, windows: list))
        }
    }

    @MainActor
    func testOverlappingAccessibilityWindowsRequireUniqueTitle() {
        let frame = CGRect(x: 20, y: 30, width: 600, height: 400)
        let windows = [("One", frame), ("Two", frame)]
        XCTAssertEqual(MacHostBackend.fallbackAXWindowIndex(title: "Two", frame: frame, candidates: windows), 1)
        XCTAssertNil(MacHostBackend.fallbackAXWindowIndex(title: nil, frame: frame, candidates: windows))
        XCTAssertNil(MacHostBackend.fallbackAXWindowIndex(title: "Same", frame: frame,
            candidates: [("Same", frame), ("Same", frame)]))
        XCTAssertNil(MacHostBackend.fallbackAXWindowIndex(title: nil, frame: frame,
            candidates: [(nil, frame), (nil, frame)]))
    }

    func testReattachUsesOnlyDetachedWindowsOfTheSameApp() {
        var detached = DetachedProxyWindows()
        detached.insert(.init(window: .init(value: 1), app: .init(value: "a"), title: "", bounds: nil))
        detached.insert(.init(window: .init(value: 2), app: .init(value: "b"), title: "", bounds: nil))
        detached.insert(.init(window: .init(value: 3), app: .init(value: "a"), title: "", bounds: nil))
        detached.remove(3)
        detached.resize(1, bounds: .init(width: 620, height: 400))
        let restored = detached.take(appID: "a")
        XCTAssertEqual(restored.map(\.id), [1])
        XCTAssertEqual(restored.first?.bounds?.width, 620)
        XCTAssertTrue(detached.take(appID: "a").isEmpty)
        XCTAssertEqual(detached.take(appID: "b").map(\.id), [2])
    }

    func testReconnectKeepsDetachedWindowsOnlyForMatchingSurfaces() {
        var detached = DetachedProxyWindows()
        let original = RemoteSurface(window: .init(value: 8), app: .init(value: "editor"),
                                     title: "Before", bounds: nil, instance: .init(value: 10))
        detached.insert(original)
        detached.insert(.init(window: .init(value: 9), app: original.app,
                              title: "", bounds: nil, instance: original.instance))
        let replayed = RemoteSurface(window: original.window, app: original.app, title: "After",
                                     bounds: nil, instance: original.instance)
        XCTAssertTrue(detached.refreshIfMatching(replayed))
        detached.retain(ids: [replayed.id])
        XCTAssertEqual(detached.take(appID: "editor").map(\.title), ["After"])

        detached.insert(original)
        let reused = RemoteSurface(window: original.window, app: original.app, title: "",
                                    bounds: nil, instance: .init(value: 11))
        XCTAssertFalse(detached.refreshIfMatching(reused))
        XCTAssertTrue(detached.take(appID: "editor").isEmpty)
    }

    func testOnlyNewMouseDownCanRequestFocus() {
        let move = RemoteInput.Pointer(x: 0.5, y: 0.5, buttons: 0)
        let press = RemoteInput.Pointer(x: 0.5, y: 0.5, buttons: 1)
        XCTAssertTrue(press.beginsPress(previous: 0))
        XCTAssertFalse(press.beginsPress(previous: 1))
        XCTAssertFalse(move.beginsPress(previous: 1))
    }

    @MainActor
    func testSimulatedLifecycleAndResize() throws {
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 8), app: .init(value: "mock"),
                                    title: "SIMULATED", bounds: .init(width: 500, height: 300))
        let controller = RemoteWindow(surface: surface) { _ in }
        let window = try XCTUnwrap(controller.window)
        var minimized: [Bool] = []
        var closed = false
        controller.didSetMinimized = { minimized.append($0) }
        controller.didClose = { closed = true }
        controller.resize(.init(width: 700, height: 400))
        XCTAssertEqual(window.contentView?.bounds.size, NSSize(width: 700, height: 400))
        controller.display(Data([255, 0, 0, 255]), width: 1, height: 1)
        XCTAssertNotNil(window.contentView?.layer?.contents)
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification))
        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification))
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(minimized, [true, false])
        XCTAssertTrue(closed)
    }

    @MainActor
    func testRemoteWindowHidesNativeChromeAndOnlyRevealsControlsAtTop() throws {
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 9), app: nil,
                                    title: "SIMULATED", bounds: .init(width: 500, height: 300))
        var inputs: [RemoteInput] = []
        let controller = RemoteWindow(surface: surface) { inputs.append($0) }
        controller.display(Data(count: 4), width: 1, height: 1)
        let window = try XCTUnwrap(controller.window)
        XCTAssertEqual(window.title, surface.title)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertTrue(window.styleMask.contains([.fullSizeContentView, .resizable]))
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            XCTAssertTrue(try XCTUnwrap(window.standardWindowButton(button)).isHidden)
        }

        let canvas = try XCTUnwrap(window.contentView)
        canvas.layoutSubtreeIfNeeded()
        let controls = try XCTUnwrap(canvas.subviews.compactMap { $0 as? RemoteWindowControls }.first)
        let center = NSPoint(x: controls.frame.midX, y: controls.frame.maxY - 22)
        let edge = NSPoint(x: controls.frame.minX + 2, y: center.y)
        let top = NSPoint(x: center.x, y: controls.frame.maxY - 2)
        let margin = NSPoint(x: center.x, y: controls.frame.maxY - 41)
        let below = NSPoint(x: center.x, y: controls.frame.minY - 1)
        func trackingEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            let location = canvas.convert(point, to: nil)
            if type == .mouseEntered || type == .mouseExited {
                return try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                                           windowNumber: window.windowNumber, context: nil,
                                                           eventNumber: 0, trackingNumber: 0, userData: nil))
            }
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil,
                                                    eventNumber: 0, clickCount: 1, pressure: 0))
        }

        XCTAssertEqual(controls.frame.maxY, canvas.bounds.maxY)
        XCTAssertFalse(controls.isRevealed)
        XCTAssertNil(controls.hitTest(center))
        controls.mouseEntered(with: try trackingEvent(.mouseEntered, at: edge))
        controls.mouseMoved(with: try trackingEvent(.mouseMoved, at: center))
        XCTAssertFalse(controls.isRevealed)
        let target = try XCTUnwrap(canvas.hitTest(canvas.convert(center, to: canvas.superview)))
        XCTAssertTrue(target === canvas)
        target.mouseDown(with: try trackingEvent(.leftMouseDown, at: center))
        target.mouseUp(with: try trackingEvent(.leftMouseUp, at: center))
        XCTAssertEqual(inputs.compactMap { $0.event.pointer?.buttons }, [1, 0])

        controls.mouseMoved(with: try trackingEvent(.mouseMoved, at: top))
        XCTAssertTrue(controls.isRevealed)
        XCTAssertNil(controls.hitTest(top))
        controls.mouseMoved(with: try trackingEvent(.mouseMoved, at: center))
        XCTAssertTrue(controls.isRevealed)
        XCTAssertNotNil(controls.hitTest(center))
        XCTAssertNil(controls.hitTest(edge))
        controls.mouseMoved(with: try trackingEvent(.mouseMoved, at: margin))
        XCTAssertTrue(controls.isRevealed)
        XCTAssertNil(controls.hitTest(margin))
        controls.mouseMoved(with: try trackingEvent(.mouseMoved, at: below))
        XCTAssertFalse(controls.isRevealed)
        controls.mouseMoved(with: try trackingEvent(.mouseMoved, at: top))
        XCTAssertTrue(controls.isRevealed)
        controls.mouseExited(with: try trackingEvent(.mouseExited, at: top))
        XCTAssertFalse(controls.isRevealed)
        XCTAssertNil(controls.hitTest(center))

        let capsule = try XCTUnwrap(controls.subviews.first as? NSVisualEffectView)
        let stack = try XCTUnwrap(capsule.subviews.first as? NSStackView)
        let close = try XCTUnwrap(stack.arrangedSubviews.last as? NSButton)
        var requestedClose = false
        var closed = false
        controller.requestClose = { requestedClose = true }
        controller.didClose = { closed = true }
        close.performClick(nil)
        XCTAssertTrue(requestedClose)
        XCTAssertFalse(closed)
    }

    @MainActor
    func testReconnectKeepsNativeWindowAndDropsInputUntilItResumes() throws {
        _ = NSApplication.shared
        let original = RemoteSurface(window: .init(value: 8), app: .init(value: "mock"),
                                     title: "Before", bounds: .init(width: 500, height: 300))
        var sent: [RemoteInput] = []
        let controller = RemoteWindow(surface: original) { sent.append($0) }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView as? RemoteCanvas)
        let controls = try XCTUnwrap(canvas.subviews.compactMap { $0 as? RemoteWindowControls }.first)
        let badge = try XCTUnwrap(canvas.subviews.compactMap { $0 as? WaitingFrameIndicator }.first)
        XCTAssertFalse(badge.isHidden)
        controller.display(Data(count: 5 * 3 * 4), width: 5, height: 3)
        let image = try XCTUnwrap(canvas.layer?.contents as AnyObject?)
        let mouseDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .init(x: 20, y: 20),
                                                        modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: .init(x: 20, y: 20),
                                                    modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                timestamp: 0, windowNumber: 0, context: nil, characters: "b",
                                                charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        canvas.mouseDown(with: mouseDown)
        canvas.keyDown(with: key)
        XCTAssertEqual(sent.count, 2)

        controller.setReconnecting(true)
        canvas.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertFalse(controls.isRevealed)
        XCTAssertFalse(badge.isHidden)
        XCTAssertTrue(canvas.bounds.contains(badge.frame))
        XCTAssertNil(badge.hitTest(NSPoint(x: badge.frame.midX, y: badge.frame.midY)))
        canvas.mouseDown(with: mouseDown)
        canvas.mouseDragged(with: drag)
        canvas.keyDown(with: key)
        XCTAssertEqual(sent.count, 2)

        let updated = RemoteSurface(window: original.window, app: original.app, title: "After", bounds: original.bounds)
        controller.updateSurface(updated, localIME: false)
        controller.setReconnecting(false)
        XCTAssertTrue(controller.window === window)
        XCTAssertTrue(canvas.layer?.contents as AnyObject? === image)
        XCTAssertEqual(window.title, "After")
        XCTAssertTrue(badge.isHidden)
        canvas.keyUp(with: key)
        canvas.mouseDragged(with: drag)
        XCTAssertEqual(sent.count, 2)
        let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: mouseDown.locationInWindow,
                                                    modifierFlags: [], timestamp: 1, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        canvas.mouseMoved(with: move)
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent.last?.event.pointer?.buttons, 0)
        canvas.keyDown(with: key)
        XCTAssertEqual(sent.last?.event.key?.pressed, true)
    }

    @MainActor
    func testFileDropAcceptanceIsPausedDuringReconnect() {
        let canvas = RemoteCanvas(id: 8, onDropFiles: { _ in }) { _ in }
        XCTAssertTrue(canvas.acceptsFileDrops)
        canvas.reconnecting = true
        XCTAssertFalse(canvas.acceptsFileDrops)
        canvas.reconnecting = false
        XCTAssertTrue(canvas.acceptsFileDrops)
    }

    @MainActor
    func testRemoteWindowControlsRemainVisibleOnDiagonalApproachFromTopEdge() throws {
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 9), app: nil,
                                    title: "SIMULATED", bounds: .init(width: 500, height: 300))
        let controller = RemoteWindow(surface: surface) { _ in }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView)
        canvas.layoutSubtreeIfNeeded()
        let controls = try XCTUnwrap(canvas.subviews.compactMap { $0 as? RemoteWindowControls }.first)
        let center = controls.frame.midX
        let top = controls.frame.maxY
        let approach: [(point: NSPoint, hitsControls: Bool)] = [
            (.init(x: center - 120, y: top - 2), false),
            (.init(x: center - 90, y: top - 12), false),
            (.init(x: center - 40, y: top - 22), true)
        ]
        XCTAssertFalse(controls.isRevealed)
        for (point, hitsControls) in approach {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: canvas.convert(point, to: nil),
                                                         modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            controls.mouseMoved(with: event)
            XCTAssertTrue(controls.isRevealed, "Capsule hid at \(point)")
            XCTAssertEqual(controls.hitTest(point) != nil, hitsControls)
        }
    }

    @MainActor
    func testRevealedRemoteWindowControlsPassClicksThroughTransparentCorners() throws {
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 9), app: nil,
                                    title: "SIMULATED", bounds: .init(width: 500, height: 300))
        var inputs: [RemoteInput] = []
        let controller = RemoteWindow(surface: surface) { inputs.append($0) }
        controller.display(Data(count: 4), width: 1, height: 1)
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView)
        canvas.layoutSubtreeIfNeeded()
        let controls = try XCTUnwrap(canvas.subviews.compactMap { $0 as? RemoteWindowControls }.first)
        let capsule = try XCTUnwrap(controls.subviews.first as? NSVisualEffectView)
        let stack = try XCTUnwrap(capsule.subviews.first as? NSStackView)
        let close = try XCTUnwrap(stack.arrangedSubviews.last as? NSButton)

        func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                                            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        }

        let revealPoint = NSPoint(x: controls.frame.midX, y: controls.frame.maxY - 2)
        controls.mouseMoved(with: try mouseEvent(.mouseMoved, at: revealPoint))
        XCTAssertTrue(controls.isRevealed)

        let corner = capsule.convert(NSPoint(x: capsule.bounds.minX + 1, y: capsule.bounds.maxY - 1), to: canvas)
        let remoteTarget = try XCTUnwrap(canvas.hitTest(canvas.convert(corner, to: canvas.superview)))
        XCTAssertTrue(remoteTarget === canvas)
        remoteTarget.mouseDown(with: try mouseEvent(.leftMouseDown, at: corner))
        remoteTarget.mouseUp(with: try mouseEvent(.leftMouseUp, at: corner))
        XCTAssertEqual(inputs.compactMap { $0.event.pointer?.buttons }, [1, 0])

        let closeCenter = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: canvas.superview)
        let localTarget = try XCTUnwrap(canvas.hitTest(closeCenter) as? NSButton)
        XCTAssertTrue(localTarget === close)
        var requestedClose = false
        controller.requestClose = { requestedClose = true }
        localTarget.performClick(nil)
        XCTAssertTrue(requestedClose)
        XCTAssertEqual(inputs.compactMap { $0.event.pointer?.buttons }, [1, 0])
    }

    @MainActor
    func testSynchronizedResizeKeepsFrameAtHostSizeAndAppliesAuthoritativeBounds() throws {
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 8), app: .init(value: "mock"),
                                    title: "SIMULATED", bounds: .init(width: 500, height: 300))
        var requests: [NSSize] = []
        let controller = RemoteWindow(surface: surface, deliver: { _ in }, requestResize: { bounds, _ in
            requests.append(NSSize(width: bounds.width, height: bounds.height))
        })
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView as? RemoteCanvas)
        controller.display(Data(count: 1000 * 600 * 4), width: 1000, height: 600)
        XCTAssertEqual(canvas.imageRect.size, NSSize(width: 500, height: 300))

        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification))
        window.setContentSize(NSSize(width: 700, height: 400))
        XCTAssertEqual(canvas.imageRect.size, NSSize(width: 500, height: 300))
        controller.resize(.init(width: 650, height: 350))
        XCTAssertEqual(canvas.bounds.size, NSSize(width: 700, height: 400))
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))
        XCTAssertEqual(requests.last, NSSize(width: 700, height: 400))

        let requestCount = requests.count
        controller.display(Data(count: 1200 * 700 * 4), width: 1200, height: 700)
        XCTAssertEqual(canvas.imageRect.size, NSSize(width: 500, height: 300))
        controller.resize(.init(width: 600, height: 350))
        XCTAssertEqual(canvas.bounds.size, NSSize(width: 600, height: 350))
        XCTAssertEqual(canvas.imageRect.size, canvas.bounds.size)
        XCTAssertEqual(requests.count, requestCount)
    }

    @MainActor
    func testOversizedSynchronizedWindowFitsScreenWithoutRequestingHostResize() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let large = 4 * Int(max(screen.visibleFrame.width, screen.visibleFrame.height).rounded(.up))
        let surface = RemoteSurface(window: .init(value: 8), app: .init(value: "mock"),
                                    title: "SIMULATED", bounds: .init(width: large, height: large / 2))
        var requests: [NSSize] = []
        var input: [RemoteInput] = []
        let controller = RemoteWindow(surface: surface, deliver: { input.append($0) }, requestResize: { bounds, _ in
            requests.append(NSSize(width: bounds.width, height: bounds.height))
        })
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView as? RemoteCanvas)
        let visible = try XCTUnwrap(window.screen ?? NSScreen.main).visibleFrame
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(visible.contains(window.frame))
        controller.display(Data(count: 400 * 200 * 4), width: 400, height: 200)
        XCTAssertTrue(canvas.bounds.contains(canvas.imageRect))
        XCTAssertEqual(canvas.imageRect.width, 2 * canvas.imageRect.height, accuracy: 0.01)

        controller.resize(.init(width: 500, height: 300))
        controller.display(Data(count: 500 * 300 * 4), width: 500, height: 300)
        XCTAssertEqual(canvas.imageRect.size, NSSize(width: 500, height: 300))

        controller.resize(.init(width: large / 2, height: large))
        controller.display(Data(count: 200 * 400 * 4), width: 200, height: 400)
        XCTAssertTrue(visible.contains(window.frame))
        let image = canvas.imageRect
        XCTAssertTrue(canvas.bounds.contains(image))
        XCTAssertEqual(image.height, 2 * image.width, accuracy: 0.01)
        let point = canvas.convert(CGPoint(x: image.minX + image.width * 0.75,
                                           y: image.maxY - image.height * 0.25), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
                                                    modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        canvas.mouseDown(with: click)
        let pointer = try XCTUnwrap(input.last?.event.pointer)
        XCTAssertEqual(pointer.x, 0.75, accuracy: 0.001)
        XCTAssertEqual(pointer.y, 0.25, accuracy: 0.001)

        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification))
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))
        XCTAssertTrue(requests.isEmpty)

        let dragged = NSSize(width: canvas.bounds.width + 25, height: canvas.bounds.height)
        let available = window.contentRect(forFrameRect: visible).size
        let scale = min(available.width / CGFloat(large / 2), available.height / CGFloat(large))
        let expected = NSSize(width: large / 2 + Int((25 / scale).rounded()), height: large)
        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification))
        window.setContentSize(dragged)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification))
        XCTAssertEqual(requests.last, expected)
        controller.resize(.init(width: Int(expected.width), height: large))
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))
        XCTAssertEqual(requests.last, expected)
    }

    @MainActor
    func testShorteningScaledWindowKeepsDraggedViewportForMatchingReply() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let multiple = 1 + Int(screen.visibleFrame.height / 2000)
        let width = 1500 * multiple, height = 2000 * multiple
        let original = RemoteSurface.Bounds(width: width, height: height)
        let surface = RemoteSurface(window: .init(value: 8), app: .init(value: "mock"),
                                    title: "SIMULATED", bounds: original)
        var requests: [(bounds: RemoteSurface.Bounds, id: UInt64)] = []
        let controller = RemoteWindow(surface: surface, deliver: { _ in }, requestResize: { bounds, id in
            requests.append((bounds, id))
        })
        controller.display(Data(count: 300 * 400 * 4), width: 300, height: 400)
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView as? RemoteCanvas)
        let initial = canvas.bounds.size
        XCTAssertLessThan(initial.height, CGFloat(height))
        func dragBottom(to size: NSSize) {
            controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification))
            window.setContentSize(size)
            controller.windowDidResize(Notification(name: NSWindow.didResizeNotification))
            controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))
        }

        let dragged = NSSize(width: initial.width, height: initial.height - 100)
        dragBottom(to: dragged)
        let first = try XCTUnwrap(requests.first)
        let latest = try XCTUnwrap(requests.last)
        XCTAssertNotEqual(first.id, latest.id)
        XCTAssertEqual(latest.bounds.width, width)
        XCTAssertLessThan(latest.bounds.height, height)

        controller.resize(.init(width: 500, height: 300), requestID: first.id)
        XCTAssertEqual(canvas.bounds.size, dragged)
        controller.resize(latest.bounds, requestID: latest.id)
        XCTAssertEqual(canvas.bounds.width, initial.width)
        XCTAssertLessThanOrEqual(canvas.bounds.height, dragged.height)

        let shorter = NSSize(width: dragged.width, height: dragged.height - 50)
        dragBottom(to: shorter)
        let rejected = try XCTUnwrap(requests.last)
        controller.resize(latest.bounds, requestID: rejected.id)
        // The host rejected a shorter aspect ratio. Keep the height, trim
        // the excess width and preserve the actual proportions.
        XCTAssertEqual(canvas.bounds.height, shorter.height, accuracy: 1)
        XCTAssertLessThan(canvas.bounds.width, shorter.width)
        let fittedWidth = shorter.height * CGFloat(latest.bounds.width) / CGFloat(latest.bounds.height)
        XCTAssertEqual(canvas.bounds.width, fittedWidth, accuracy: 1)

        dragBottom(to: NSSize(width: shorter.width, height: shorter.height - 25))
        controller.resize(original)
        XCTAssertEqual(canvas.bounds.size, initial)
    }

    @MainActor
    func testHostLimitedViewportRejectsPaddingInputButFinishesImageDrags() throws {
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 8), app: .init(value: "mock"),
                                    title: "SIMULATED", bounds: .init(width: 300, height: 200))
        var input: [RemoteInput] = []
        var request: (RemoteSurface.Bounds, UInt64)?
        let controller = RemoteWindow(surface: surface, deliver: { input.append($0) }, requestResize: { bounds, id in
            request = (bounds, id)
        })
        controller.display(Data(count: 300 * 200 * 4), width: 300, height: 200)
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView as? RemoteCanvas)
        let viewport = NSSize(width: 500, height: 350)
        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification))
        window.setContentSize(viewport)
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))
        let (requested, id) = try XCTUnwrap(request)
        let actual = try XCTUnwrap(MacHostBackend.clampedResize(CGSize(width: requested.width, height: requested.height),
                                                               origin: CGPoint(x: 100, y: 100),
                                                               visibleFrames: [CGRect(x: 0, y: 0, width: 400, height: 300)]))
        XCTAssertEqual(actual, NSSize(width: 300, height: 200))
        // Before acknowledgement, clicks in the temporary padding must
        // still be ignored and drags must finish at the edge of the picture.
        XCTAssertEqual(canvas.bounds.size, viewport)
        XCTAssertEqual(canvas.imageRect.size, actual)
        let inside = CGPoint(x: canvas.imageRect.midX, y: canvas.imageRect.midY)
        let padding = CGPoint(x: canvas.bounds.maxX - 10, y: canvas.bounds.minY + 10)
        XCTAssertTrue(canvas.bounds.contains(padding))
        XCTAssertFalse(canvas.imageRect.contains(padding))

        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                                            modifierFlags: [], timestamp: 0, windowNumber: 0,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        }

        let gestures: [(NSEvent.EventType, NSEvent.EventType, NSEvent.EventType, UInt32)] = [
            (.leftMouseDown, .leftMouseDragged, .leftMouseUp, 1),
            (.rightMouseDown, .rightMouseDragged, .rightMouseUp, 2),
        ]
        for (down, drag, up, bit) in gestures {
            let press = down == .leftMouseDown ? canvas.mouseDown(with:) : canvas.rightMouseDown(with:)
            let move = down == .leftMouseDown ? canvas.mouseDragged(with:) : canvas.rightMouseDragged(with:)
            let release = down == .leftMouseDown ? canvas.mouseUp(with:) : canvas.rightMouseUp(with:)
            press(try mouse(down, at: padding))
            move(try mouse(drag, at: inside))
            release(try mouse(up, at: inside))
            XCTAssertTrue(input.isEmpty)
            input.removeAll()

            press(try mouse(down, at: inside))
            move(try mouse(drag, at: padding))
            release(try mouse(up, at: padding))
            let pointers = input.compactMap(\.event.pointer)
            XCTAssertEqual(pointers.map(\.buttons), [bit, bit, 0])
            XCTAssertEqual(pointers.dropFirst().map(\.x), [1, 1])
            XCTAssertEqual(pointers.dropFirst().map(\.y), [1, 1])
            input.removeAll()
        }

        func scroll(at point: CGPoint) throws -> NSEvent {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                               wheelCount: 1, wheel1: 10, wheel2: 0, wheel3: 0))
            let location = canvas.convert(point, to: nil)
            event.location = CGPoint(x: location.x, y: CGDisplayBounds(CGMainDisplayID()).height - location.y)
            let wrapped = try XCTUnwrap(NSEvent(cgEvent: event))
            XCTAssertEqual(canvas.convert(wrapped.locationInWindow, from: nil), point)
            return wrapped
        }

        canvas.scrollWheel(with: try scroll(at: padding))
        XCTAssertTrue(input.isEmpty)
        input.removeAll()
        canvas.scrollWheel(with: try scroll(at: inside))
        XCTAssertEqual(input.count, 2)
        XCTAssertNotNil(input.first?.event.pointer)
        XCTAssertEqual(input.last?.event.scroll?.dy, 10)
        input.removeAll()

        let lineEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                              wheelCount: 1, wheel1: -2, wheel2: 0, wheel3: 0))
        let insideWindow = canvas.convert(inside, to: nil)
        lineEvent.location = CGPoint(x: insideWindow.x, y: CGDisplayBounds(CGMainDisplayID()).height - insideWindow.y)
        canvas.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: lineEvent)))
        XCTAssertEqual(input.last?.event.scroll?.dy, -56)

        controller.resize(.init(width: Int(actual.width), height: Int(actual.height)), requestID: id)
        controller.display(Data(count: 300 * 200 * 4), width: 300, height: 200)
        XCTAssertEqual(canvas.bounds.size, actual)
        XCTAssertEqual(canvas.imageRect, canvas.bounds)
        input.removeAll()
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 297, y: 10)))
        let edge = try XCTUnwrap(input.last?.event.pointer)
        XCTAssertEqual(edge.x, 0.99, accuracy: 0.001)
        XCTAssertEqual(edge.y, 0.95, accuracy: 0.001)
    }

    @MainActor
    func testStillFramesRecoverFromMissingGeometryAndReturnToOriginalAspect() async throws {
        _ = NSApplication.shared
        let surface = RemoteSurface(window: .init(value: 3), app: nil, title: "Still",
                                    bounds: .init(width: 500, height: 300))
        let controller = RemoteWindow(surface: surface, deliver: { _ in }, requestResize: { _, _ in XCTFail() })
        defer { controller.close() }
        let canvas = try XCTUnwrap(controller.window?.contentView as? RemoteCanvas)
        controller.display(Data(count: 450 * 300 * 4), width: 450, height: 300)
        XCTAssertTrue(controller.isWaitingForFrame)
        try await Task.sleep(for: .milliseconds(380))
        XCTAssertFalse(controller.isWaitingForFrame)
        XCTAssertEqual(canvas.bounds.size, CGSize(width: 450, height: 300))
        XCTAssertEqual(canvas.imageRect, canvas.bounds)
        controller.display(Data(count: 500 * 300 * 4), width: 500, height: 300)
        try await Task.sleep(for: .milliseconds(380))
        XCTAssertEqual(canvas.bounds.size, CGSize(width: 500, height: 300))
        XCTAssertEqual(canvas.imageRect, canvas.bounds)
    }

    @MainActor
    func testNativeZoomUsesConfirmedSizeOnceAndIgnoresStaleSurface() async throws {
        _ = NSApplication.shared
        var requests: [(RemoteSurface.Bounds, UInt64)] = []
        let surface = RemoteSurface(window: .init(value: 3), app: nil, title: "Original",
                                    bounds: .init(width: 400, height: 250))
        let controller = RemoteWindow(surface: surface, deliver: { _ in },
                                      requestResize: { requests.append(($0, $1)) })
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView as? RemoteCanvas)
        controller.display(Data(count: 400 * 250 * 4), width: 400, height: 250)
        window.setContentSize(NSSize(width: 650, height: 340))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification))
        try await Task.sleep(for: .milliseconds(240))
        let (target, id) = try XCTUnwrap(requests.last)
        XCTAssertEqual(target.width, 650)
        XCTAssertEqual(target.height, 340)
        var stale = surface
        stale.bounds = .init(width: 640, height: 340)
        controller.resize(stale.bounds!, requestID: id + 1, updatedSurface: stale)
        XCTAssertEqual(controller.surface.bounds?.width, 400)
        XCTAssertEqual(canvas.bounds.width, 650)
        controller.resize(.init(width: 604, height: 340), requestID: id)
        controller.display(Data(count: 604 * 340 * 4), width: 604, height: 340)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(canvas.bounds.size, CGSize(width: 604, height: 340))
        XCTAssertEqual(canvas.bounds, canvas.imageRect)
    }

    func testClipboardUTF8Bounds() {
        let text = String(repeating: "中文", count: 100_000)
        XCTAssertEqual(MacHostBackend.clipboardText(Data(text.utf8)), text)
        XCTAssertNotNil(MacHostBackend.clipboardText(Data(repeating: 65, count: 1_048_576)))
        XCTAssertNil(MacHostBackend.clipboardText(Data(repeating: 65, count: 1_048_577)))
        XCTAssertNil(MacHostBackend.clipboardText(Data([0xff])))
        XCTAssertEqual(HostPolicy().wireValue(for: "peer")["clipboard"] as? Bool, true)
    }

    @MainActor
    func testHostResizeStaysOnOriginDisplay() {
        let displays = [CGRect(x: -900, y: -100, width: 900, height: 800),
                        CGRect(x: 0, y: 20, width: 1280, height: 700)]
        XCTAssertEqual(MacHostBackend.clampedResize(CGSize(width: 1500, height: 900),
                                                    origin: CGPoint(x: -500, y: -40), visibleFrames: displays),
                       CGSize(width: 500, height: 740))
        XCTAssertNil(MacHostBackend.clampedResize(CGSize(width: 300, height: 100),
                                                  origin: CGPoint(x: -15, y: 300), visibleFrames: displays))
    }

    @MainActor
    func testReconnectCancelsInFlightLiveResize() throws {
        let surface = RemoteSurface(window: .init(value: (10 << 32) | 7), app: nil,
                                    title: "SIMULATED", bounds: .init(width: 500, height: 300))
        var requests: [UInt64] = []
        let controller = RemoteWindow(surface: surface, deliver: { _ in }, requestResize: { _, id in requests.append(id) })
        controller.display(Data(count: 500 * 300 * 4), width: 500, height: 300)
        let window = try XCTUnwrap(controller.window)
        let start = Notification(name: NSWindow.willStartLiveResizeNotification)
        let end = Notification(name: NSWindow.didEndLiveResizeNotification)
        controller.windowWillStartLiveResize(start)
        window.setContentSize(NSSize(width: 600, height: 400))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification))
        let sent = requests
        let stale = try XCTUnwrap(sent.last)
        controller.setReconnecting(true)
        controller.windowWillStartLiveResize(start)
        controller.setReconnecting(false)
        controller.windowDidEndLiveResize(end)
        controller.resize(.init(width: 600, height: 400), requestID: stale)
        XCTAssertEqual(requests, sent)
        XCTAssertEqual(window.contentView?.bounds.size, NSSize(width: 500, height: 300))
    }

    @MainActor
    func testSimulatedChannelRoundTripsFramesAndInput() async throws {
        let (a, b) = try ProxyChannel.pair()
        let parent = ProxyChannel(input: a, output: a)
        let child = ProxyChannel(input: b, output: b)
        defer { parent.disconnect(); child.disconnect() }
        let gotFrame = expectation(description: "SIMULATED frame received by helper")
        let gotInput = expectation(description: "SIMULATED input received by parent")
        let expected = [
            RemoteInput(window: .init(value: 7), modifiers: 8, event: .init(key: .init(usage: 0x16, pressed: true))),
            RemoteInput(window: .init(value: 7), modifiers: 0, event: .init(pointer: .init(x: 0.4, y: 0.5, buttons: 1, clickCount: 2))),
            RemoteInput(window: .init(value: 7), modifiers: 1, event: .init(scroll: .init(dx: 0, dy: -5)))
        ]
        gotInput.expectedFulfillmentCount = expected.count
        var received: [RemoteInput] = []
        parent.start { message, _ in
            XCTAssertEqual(message.kind, .input)
            XCTAssertEqual(message.id, 7)
            if let input = message.input { received.append(input) }
            gotInput.fulfill()
        } ended: {}
        child.start { message, data in
            XCTAssertEqual(message.kind, .frame)
            XCTAssertEqual(message.width, 1)
            XCTAssertEqual(message.height, 1)
            XCTAssertEqual(data, Data([1, 2, 3, 255]))
            expected.forEach { child.send(.init(kind: .input, id: 7, input: $0)) }
            gotFrame.fulfill()
        } ended: {}
        parent.display(.init(bytes: Data([1, 2, 3, 255]), width: 1, height: 1), id: 7)
        await fulfillment(of: [gotFrame, gotInput], timeout: 3)
        XCTAssertEqual(received, expected)
    }

    @MainActor
    func testScreenRecordingRejectionHasExplicitMessage() {
        XCTAssertEqual(CoreSession.windowRejection("screen_recording_denied"), "Host has not authorized Screen Recording.")
        XCTAssertEqual(CoreSession.windowRejection("application is not shared"), "application is not shared")
        XCTAssertEqual(CoreSession.windowRejection("input_target_unavailable"),
                       "Input was not sent because the Host could not verify the target window.")
    }

    @MainActor
    func testHostRejectsLaunchWhenScreenRecordingIsUnavailable() async {
        let suite = "SRA.Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.sharing = .all
        var trusted = true
        let backend = MacHostBackend(model: model, screenRecordingAllowed: { false }, peerIsTrusted: { _ in trusted })
        let request = Data(#"{"value":"app","peer":"test"}"#.utf8)
        let reply = await backend.launch(request)
        XCTAssertEqual(reply, Data(#""screen_recording_denied""#.utf8))
        trusted = false
        let revoked = await backend.launch(request)
        XCTAssertNil(revoked)
    }
}
#endif
