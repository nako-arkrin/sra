import CoreGraphics
import Foundation
import VirtualDisplayBridge

@MainActor
final class HostVirtualDisplay {
    struct Screen {
        let bounds: () -> CGRect?
    }

    private(set) var placementEpoch: UUID?
    var enabled: Bool { placementEpoch != nil }
    private let makeScreen: () -> Screen?
    private var screen: Screen?

    init(enabled: Bool, makeScreen: (() -> Screen?)? = nil) {
        self.placementEpoch = enabled ? UUID() : nil
        self.makeScreen = makeScreen ?? Self.createScreen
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
            screen = makeScreen()
        }
        return bounds != nil
    }

    func stop() { screen = nil }

    func managesLaunch(_ epoch: UUID?, ownerConnected: Bool) -> Bool {
        ownerConnected && epoch != nil && epoch == placementEpoch
    }

    func placeWindow(_ frame: CGRect, launchEpoch: UUID?, ownerConnected: Bool, allowed: @autoclosure () -> Bool,
                     move: (CGPoint) -> Void) -> Bool {
        guard managesLaunch(launchEpoch, ownerConnected: ownerConnected) else { return true }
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
        guard !display.contains(window.origin) else { return nil }
        return CGPoint(x: display.minX + max(24, (display.width - window.width) / 2),
                       y: display.minY + max(32, (display.height - window.height) / 2))
    }

    private static func createScreen() -> Screen? {
        let main = CGMainDisplayID()
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success else { return nil }
        var existing = [CGDirectDisplayID](repeating: 0, count: Int(count))
        if count != 0 {
            guard CGGetActiveDisplayList(count, &existing, &count) == .success else { return nil }
        }
        let origin = extendedOrigin(existing: existing.prefix(Int(count)).map { CGDisplayBounds($0) })
        var id: CGDirectDisplayID = 0
        guard let display = SRACreateVirtualDisplay(&id) else { return nil }
        let needsUnmirror = CGDisplayIsInMirrorSet(id) != 0
        let needsOrigin = origin.map { CGDisplayBounds(id).origin != $0 } ?? false
        if needsUnmirror || needsOrigin {
            var configuration: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return nil }
            if needsUnmirror,
               CGConfigureDisplayMirrorOfDisplay(configuration, id, kCGNullDirectDisplay) != .success {
                CGCancelDisplayConfiguration(configuration)
                return nil
            }
            if let origin, needsOrigin,
               CGConfigureDisplayOrigin(configuration, id, Int32(origin.x), Int32(origin.y)) != .success {
                CGCancelDisplayConfiguration(configuration)
                return nil
            }
            guard CGCompleteDisplayConfiguration(configuration, .forSession) == .success else { return nil }
        }
        let screen = Screen(bounds: { [display, id] in
            withExtendedLifetime(display) {
                let bounds = CGDisplayBounds(id)
                guard CGDisplayIsActive(id) != 0, CGDisplayIsInMirrorSet(id) == 0,
                      !bounds.isEmpty else { return nil }
                return bounds
            }
        })
        for attempt in 0..<20 {
            if screen.bounds() != nil, !existing.contains(main) || CGMainDisplayID() == main {
                return screen
            }
            if attempt < 19 {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        return nil
    }
}
