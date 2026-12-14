import AppKit

struct RemoteWindowContext: Codable, Equatable {
    struct Item: Codable, Equatable {
        let id: String
        let title: String
        let enabled: Bool
        let checked: Bool
        let shortcut: String
        let modifiers: UInt32
        let children: [Item]
    }

    struct Caret: Codable, Equatable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        func inImage(_ image: CGRect) -> CGRect {
            CGRect(x: image.minX + x * image.width,
                   y: image.maxY - (y + height) * image.height,
                   width: max(1, width * image.width),
                   height: max(1, height * image.height))
        }
    }

    let window: WireID<UInt64>
    let menus: [Item]
    let caret: Caret?
    let editableText: Bool?
    var requestID: String? = nil

    enum CodingKeys: String, CodingKey {
        case window, menus, caret
        case editableText = "editable_text"
        case requestID = "request_id"
    }
}

#if DEBUG || SRA_EXPERIMENTAL_TRIAL
@MainActor
final class RemoteMenuBar: NSObject {
    private final class MainMenu: NSMenu {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            item(at: 0)?.submenu?.performKeyEquivalent(with: event) ?? false
        }
    }

    private final class Action: NSObject {
        let window: UInt64
        let item: String
        init(window: UInt64, item: String) { self.window = window; self.item = item }
    }

    let menu: NSMenu = MainMenu()
    private let deliver: (RemoteInput) -> Void
    private var activeWindow: UInt64?
    private var displayed: [RemoteWindowContext.Item] = []

    init(applicationItem: NSMenuItem, deliver: @escaping (RemoteInput) -> Void) {
        self.deliver = deliver
        super.init()
        menu.autoenablesItems = false
        menu.addItem(applicationItem)
    }

    func update(window: UInt64?, items: [RemoteWindowContext.Item]) {
        guard activeWindow != window || displayed != items else { return }
        activeWindow = window
        displayed = items
        while menu.numberOfItems > 1 { menu.removeItem(at: 1) }
        guard let window else { return }
        for item in items where !item.children.isEmpty { menu.addItem(makeItem(item, window: window)) }
    }

    private func makeItem(_ model: RemoteWindowContext.Item, window: UInt64) -> NSMenuItem {
        let item = NSMenuItem(title: model.title, action: nil, keyEquivalent: "")
        item.isEnabled = model.enabled
        item.state = model.checked ? .on : .off
        if !model.children.isEmpty {
            let submenu = NSMenu(title: model.title)
            submenu.autoenablesItems = false
            model.children.forEach { submenu.addItem(makeItem($0, window: window)) }
            item.submenu = submenu
        } else {
            item.target = self
            item.action = #selector(selectItem(_:))
            item.representedObject = Action(window: window, item: model.id)
            if model.modifiers & 8 == 0 || !["q", "h", "\t"].contains(model.shortcut) {
                item.keyEquivalent = model.shortcut
                item.keyEquivalentModifierMask = NSEvent.ModifierFlags(rawValue: UInt(RemoteInput.flags(model.modifiers).rawValue))
            }
        }
        return item
    }

    @objc func selectItem(_ sender: NSMenuItem) {
        guard sender.isEnabled, let action = sender.representedObject as? Action,
              action.window == activeWindow, belongsToMenu(sender) else { return }
        deliver(.init(window: .init(value: action.window), modifiers: 0, event: .init(menuAction: action.item)))
    }

    private func belongsToMenu(_ item: NSMenuItem) -> Bool {
        var parent = item.menu
        while let current = parent {
            if current === menu { return true }
            parent = current.supermenu
        }
        return false
    }
}
#endif
