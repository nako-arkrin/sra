import AppKit

enum TitleBarDoubleClick: Equatable {
    case zoom, fill, minimize, none

    static func action(preference: String?, legacyMinimize: Bool) -> Self {
        switch preference?.lowercased() {
        case "maximize": return .zoom
        case "fill": return .fill
        case "minimize": return .minimize
        case "none": return .none
        default: return legacyMinimize ? .minimize : .zoom
        }
    }

    @MainActor func perform(on window: NSWindow) {
        switch self {
        case .zoom: window.performZoom(nil)
        case .fill:
            if #available(macOS 15, *),
               let item = NSApp.windowsMenu.flatMap(Self.fillItem(in:)), let action = item.action,
               NSApp.target(forAction: action, to: item.target, from: item) != nil,
               NSApp.sendAction(action, to: item.target, from: item) {
                return
            }
            if let screen = window.screen { window.setFrame(screen.visibleFrame, display: true, animate: true) }
        case .minimize: window.performMiniaturize(nil)
        case .none: break
        }
    }

    @MainActor private static func fillItem(in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if let action = item.action, NSStringFromSelector(action) == "_zoomFill:" { return item }
            if let submenu = item.submenu, let result = fillItem(in: submenu) { return result }
        }
        return nil
    }

    static var preferredAction: Self {
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        return action(preference: global?["AppleActionOnDoubleClick"] as? String,
                      legacyMinimize: global?["AppleMiniaturizeOnDoubleClick"] as? Bool ?? false)
    }

    @MainActor static func isInTitleBar(_ point: NSPoint, of window: NSWindow) -> Bool {
        guard let frameView = window.contentView?.superview,
              let close = window.standardWindowButton(.closeButton) else { return false }
        let nativeTitleBoundary = close.convert(close.bounds, to: nil).minY - 4
        guard point.y >= nativeTitleBoundary else { return false }
        var hit = frameView.hitTest(frameView.superview?.convert(point, from: nil) ?? point)
        while let view = hit {
            if view is NSControl { return false }
            hit = view.superview
        }
        return true
    }
}
