import CoreGraphics
import Foundation
import VirtualDisplayBridge

@MainActor
final class HostVirtualDisplay {
    struct DisplayMode: Equatable {
        let width: UInt32
        let height: UInt32
        let hiDPI: Bool

        static let `default` = DisplayMode(width: 1920, height: 1200, hiDPI: true)

        static func clamped(width: UInt32, height: UInt32, scale: UInt32) -> DisplayMode {
            let hiDPI = scale >= 2
            let maxW: Double = hiDPI ? 2048 : 3840
            let maxH: Double = hiDPI ? 1200 : 2160
            var w = max(640, Double(width))
            var h = max(480, Double(height))
            let ratio = min(1.0, maxW / w, maxH / h)
            w = (w * ratio).rounded()
            h = (h * ratio).rounded()
            // Keep dimensions even for hardware video encoders
            let evenW = max(640, UInt32(w) & ~1)
            let evenH = max(480, UInt32(h) & ~1)
            return DisplayMode(width: evenW, height: evenH, hiDPI: hiDPI)
        }
    }

    struct Screen {
        let bounds: () -> CGRect?
        let updateMode: ((DisplayMode) -> Void)?

        init(bounds: @escaping () -> CGRect?, updateMode: ((DisplayMode) -> Void)? = nil) {
            self.bounds = bounds
            self.updateMode = updateMode
        }
    }

    // A successful AX write only acknowledges the request. Confirm the actual
    // position on a later capture; never permanently blacklist a window ID.
    struct Placement {
        private(set) var attempts = 0
        private(set) var nextCheck: ContinuousClock.Instant?
        mutating func begin(at now: ContinuousClock.Instant) -> Bool {
            guard nextCheck.map({ now >= $0 }) ?? true else { return false }
            nextCheck = now.advanced(by: .milliseconds(250))
            return true
        }
        mutating func attempted(at now: ContinuousClock.Instant) {
            attempts += 1
            nextCheck = now.advanced(by: .milliseconds(min(5000, 150 << min(attempts - 1, 6))))
        }
        mutating func confirmed(at now: ContinuousClock.Instant) {
            attempts = 0
            nextCheck = now.advanced(by: .seconds(1))
        }
    }

    private(set) var placementEpoch: UUID?
    private(set) var preferredMode: DisplayMode = .default
    var enabled: Bool { placementEpoch != nil }
    private let makeScreen: (DisplayMode) -> Screen?
    private var screen: Screen?

    init(enabled: Bool, makeScreen: (() -> Screen?)? = nil) {
        self.placementEpoch = enabled ? UUID() : nil
        if let makeScreen {
            self.makeScreen = { _ in makeScreen() }
        } else {
            self.makeScreen = { mode in Self.createScreen(mode: mode) }
        }
    }

    func setPreferredMode(width: UInt32, height: UInt32, scale: UInt32) {
        let next = DisplayMode.clamped(width: width, height: height, scale: scale)
        guard next != preferredMode else { return }
        preferredMode = next
        screen?.updateMode?(next)
    }

    var bounds: CGRect? { screen?.bounds() }

    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        placementEpoch = enabled ? UUID() : nil
        if !enabled { stop() }
    }

    func prepare() -> Bool {
        guard enabled else { return true }
        if bounds == nil {
            stop()
            screen = makeScreen(preferredMode)
        }
        return bounds != nil
    }

    @discardableResult
    func startCreationIfNeeded() -> Bool {
        guard enabled else { return true }
        if screen == nil {
            screen = makeScreen(preferredMode)
        }
        return screen != nil
    }

    func prepareAsync(timeout: Duration = .seconds(3)) async -> Bool {
        guard enabled else { return true }
        if bounds != nil { return true }
        let epoch = placementEpoch
        guard startCreationIfNeeded() else { return false }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while bounds == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            guard enabled, placementEpoch == epoch else { return false }
        }
        if bounds == nil {
            stop()
            return false
        }
        return true
    }

    func stop() { screen = nil }

    func managesLaunch(_ epoch: UUID?, ownerConnected: Bool) -> Bool {
        ownerConnected && epoch != nil && epoch == placementEpoch
    }

    func placeWindow(_ frame: CGRect, launchEpoch: UUID?, ownerConnected: Bool, allowed: @autoclosure () -> Bool,
                     existingAuthorized: Bool = false, move: (CGPoint) -> Void) -> Bool {
        guard enabled, ownerConnected,
              existingAuthorized || managesLaunch(launchEpoch, ownerConnected: ownerConnected) else { return true }
        guard allowed(), let bounds else { return false }
        guard let origin = Self.destination(for: frame, on: bounds) else { return true }
        move(origin)
        return false
    }

    static func extendedOrigin(existing: [CGRect]) -> CGPoint? {
        guard let rightmost = existing.max(by: {
            $0.maxX == $1.maxX ? $0.minY > $1.minY : $0.maxX < $1.maxX
        }) else { return nil }
        return CGPoint(x: rightmost.maxX, y: rightmost.minY)
    }

    static func destination(for window: CGRect, on display: CGRect) -> CGPoint? {
        if !display.contains(window.origin) {
            let offsetX = window.width > display.width ? 24 : max(0, (display.width - window.width) / 2)
            let offsetY = window.height > display.height ? 32 : max(32, (display.height - window.height) / 2)
            return CGPoint(x: display.minX + offsetX, y: display.minY + offsetY)
        }
        // Pull windows that fit below the menu bar back inside the display when their bottom/right edge overflows,
        // so display-scoped capture never truncates them. Never request a Y inside the menu bar (<= 44pt),
        // because macOS clamps Y back down and would cause an infinite reposition loop.
        let topInset: CGFloat = 44
        let pullX = window.width <= display.width && window.maxX > display.maxX + 2
        let pullY = window.height <= display.height - topInset && window.maxY > display.maxY + 2
        guard pullX || pullY else { return nil }
        let targetX = pullX ? max(display.minX, display.maxX - window.width) : window.minX
        let targetY = pullY ? max(display.minY + topInset, display.maxY - window.height) : window.minY
        guard abs(targetX - window.minX) > 2 || abs(targetY - window.minY) > 2 else { return nil }
        return CGPoint(x: targetX, y: targetY)
    }

    private static func selectActiveDisplayMode(id: CGDirectDisplayID, mode: DisplayMode) {
        let wantW = Int(mode.width)
        let wantH = Int(mode.height)
        let wantPW = mode.hiDPI ? wantW * 2 : wantW
        let wantPH = mode.hiDPI ? wantH * 2 : wantH
        if let current = CGDisplayCopyDisplayMode(id),
           current.width == wantW, current.height == wantH,
           current.pixelWidth == wantPW, current.pixelHeight == wantPH {
            return
        }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any] as CFDictionary
        guard let allModes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else { return }
        let matched = allModes.first(where: {
            $0.width == wantW && $0.height == wantH && $0.pixelWidth == wantPW && $0.pixelHeight == wantPH
        }) ?? allModes.first(where: {
            $0.width == wantW && $0.height == wantH && (mode.hiDPI ? $0.pixelWidth > $0.width : $0.pixelWidth == $0.width)
        })
        guard let matched else { return }
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return }
        if CGConfigureDisplayWithDisplayMode(configuration, id, matched, nil) == .success {
            if CGCompleteDisplayConfiguration(configuration, .forSession) != .success {
                CGCancelDisplayConfiguration(configuration)
            }
        } else {
            CGCancelDisplayConfiguration(configuration)
        }
    }

    private static func unmirrorAndPosition(id: CGDirectDisplayID, origin: CGPoint?, mode: DisplayMode) {
        selectActiveDisplayMode(id: id, mode: mode)
        let needsUnmirror = CGDisplayIsInMirrorSet(id) != 0
        let needsOrigin = origin.map { CGDisplayBounds(id).origin != $0 } ?? false
        guard needsUnmirror || needsOrigin else { return }
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return }
        if needsUnmirror {
            _ = CGConfigureDisplayMirrorOfDisplay(configuration, id, kCGNullDirectDisplay)
        }
        if let origin, needsOrigin {
            _ = CGConfigureDisplayOrigin(configuration, id, Int32(origin.x), Int32(origin.y))
        }
        if CGCompleteDisplayConfiguration(configuration, .forSession) != .success {
            CGCancelDisplayConfiguration(configuration)
        }
    }

    private static func createScreen(mode: DisplayMode) -> Screen? {
        let main = CGMainDisplayID()
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success else { return nil }
        var existing = [CGDirectDisplayID](repeating: 0, count: Int(count))
        if count != 0 {
            guard CGGetActiveDisplayList(count, &existing, &count) == .success else { return nil }
        }
        let origin = extendedOrigin(existing: existing.prefix(Int(count)).map { CGDisplayBounds($0) })
        var id: CGDirectDisplayID = 0
        guard let display = SRACreateVirtualDisplayWithSize(&id, mode.width, mode.height, mode.hiDPI ? 1 : 0) else { return nil }
        final class ModeBox {
            var value: DisplayMode
            var cachedBounds: CGRect?
            var cachedAt: ContinuousClock.Instant?
            init(_ value: DisplayMode) { self.value = value }
        }
        let activeMode = ModeBox(mode)
        unmirrorAndPosition(id: id, origin: origin, mode: activeMode.value)
        return Screen(bounds: { [display, id, origin, existing, main, activeMode] in
            withExtendedLifetime(display) {
                let now = ContinuousClock.now
                if let cached = activeMode.cachedBounds,
                   let verifiedAt = activeMode.cachedAt,
                   verifiedAt.duration(to: now) < .milliseconds(250) {
                    return cached
                }
                let target = activeMode.value
                if let current = CGDisplayCopyDisplayMode(id) {
                    let wantPW = target.hiDPI ? Int(target.width) * 2 : Int(target.width)
                    let wantPH = target.hiDPI ? Int(target.height) * 2 : Int(target.height)
                    if current.width != Int(target.width) || current.height != Int(target.height) ||
                       current.pixelWidth != wantPW || current.pixelHeight != wantPH {
                        selectActiveDisplayMode(id: id, mode: target)
                    }
                }
                if CGDisplayIsInMirrorSet(id) != 0 {
                    unmirrorAndPosition(id: id, origin: origin, mode: target)
                }
                let bounds = CGDisplayBounds(id)
                guard CGDisplayIsActive(id) != 0,
                      CGDisplayIsInMirrorSet(id) == 0,
                      !bounds.isEmpty,
                      CGDisplayCopyDisplayMode(id) != nil,
                      !existing.contains(main) || CGMainDisplayID() == main else {
                    activeMode.cachedBounds = nil
                    activeMode.cachedAt = nil
                    return nil
                }
                activeMode.cachedBounds = bounds
                activeMode.cachedAt = now
                return bounds
            }
        }, updateMode: { [display, id, origin, activeMode] next in
            activeMode.value = next
            activeMode.cachedBounds = nil
            activeMode.cachedAt = nil
            _ = SRAUpdateVirtualDisplaySize(display, next.width, next.height, next.hiDPI ? 1 : 0)
            unmirrorAndPosition(id: id, origin: origin, mode: next)
        })
    }
}
