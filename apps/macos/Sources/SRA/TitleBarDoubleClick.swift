import AppKit

enum TitleBarDoubleClick: Equatable {
    case zoom, minimize, none

    static func action(preference: String?, legacyMinimize: Bool) -> Self {
        switch preference?.lowercased() {
        case "maximize", "fill": return .zoom
        case "minimize": return .minimize
        case "none": return .none
        default: return legacyMinimize ? .minimize : .zoom
        }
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
