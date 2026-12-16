import AppKit

enum RemoteAppClose {
    enum Choice: Equatable { case keepRunning, quit }

    static func choices(canQuit: Bool) -> [Choice] {
        canQuit ? [.keepRunning, .quit] : [.keepRunning]
    }

    static func shouldAsk(otherWindows: Bool) -> Bool { !otherWindows }

    static func noWindowChoices(canQuit: Bool) -> [Choice] {
        canQuit ? choices(canQuit: true) : []
    }

    @MainActor
    static func alert(message: String, canQuit: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        for choice in choices(canQuit: canQuit) {
            switch choice {
            case .keepRunning:
                alert.addButton(withTitle: String(localized: "Keep Running on the Host")).keyEquivalent = "\r"
            case .quit:
                alert.addButton(withTitle: String(localized: "Quit Application")).keyEquivalent = ""
            }
        }
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        return alert
    }
}
