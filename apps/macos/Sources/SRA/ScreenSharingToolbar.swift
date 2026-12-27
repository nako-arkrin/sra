#if DEBUG || SRA_EXPERIMENTAL_TRIAL
import AppKit

@MainActor
final class ScreenSharingToolbarController: NSObject, NSToolbarDelegate {
    struct DisplayOption: Equatable {
        let actionID: String
        let title: String
        let checked: Bool
        var isVirtual: Bool { actionID == "sra.desktop.display:virtual" }
    }

    enum Action {
        case setControlling(Bool)
        case toggleDynamicResolution
        case selectDisplay(String)
        case systemAction(String)
        case gatherWindows
        case togglePointerLock(Bool)
        case zoomOut
        case actualSize
        case zoomIn
        case zoomToFit
        case toggleRemoteKeyboard(Bool)
        case syncClipboard
    }

    private enum ItemID {
        static let modeGroup = NSToolbarItem.Identifier("sra.screensharing.modeGroup")
        static let desktopGroup = NSToolbarItem.Identifier("sra.screensharing.desktopGroup")
        static let zoomGroup = NSToolbarItem.Identifier("sra.screensharing.zoomGroup")
        static let zoomToFit = NSToolbarItem.Identifier("sra.screensharing.zoomToFit")
        static let pointerLock = NSToolbarItem.Identifier("sra.screensharing.pointerLock")
        static let gatherWindows = NSToolbarItem.Identifier("sra.screensharing.gatherWindows")
        static let remoteKeyboard = NSToolbarItem.Identifier("sra.screensharing.remoteKeyboard")
        static let clipboard = NSToolbarItem.Identifier("sra.screensharing.clipboard")
    }

    let toolbar: NSToolbar
    private let onAction: (Action) -> Void

    private(set) var isControlling = true
    private(set) var isVirtualDisplay = true
    private(set) var isDynamicResolution = true
    private(set) var isZoomToFit = true
    private(set) var isPointerLocked = false
    private(set) var remoteKeyboardEnabled = true
    private(set) var displays: [DisplayOption] = [
        DisplayOption(
            actionID: "sra.desktop.display:virtual",
            title: String(localized: "Remote Desktop Virtual Display"),
            checked: true
        ),
    ]

    private let modeControl = NSSegmentedControl()
    private let desktopControl = NSSegmentedControl()
    private let zoomControl = NSSegmentedControl()
    private let zoomToFitButton = NSButton()
    private let pointerLockButton = NSButton()
    private let remoteKeyboardButton = NSButton()

    init(onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        self.toolbar = NSToolbar(identifier: "io.github.nako-arkrin.sra.ScreenSharingToolbar")
        super.init()

        configureModeControl()
        configureDesktopControl()
        configureZoomControl()
        configureAuxButtons()

        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = false
        refreshControls()
    }

    func applyContextMenus(_ menus: [RemoteWindowContext.Item]) {
        if let displayMenu = menus.first(where: { $0.id == "sra.desktop.menu.displays" }),
           !displayMenu.children.isEmpty {
            displays = displayMenu.children.map {
                DisplayOption(actionID: $0.id, title: $0.title, checked: $0.checked)
            }
            isVirtualDisplay = displays.first(where: \.checked)?.isVirtual ?? false
        }
        if let viewMenu = menus.first(where: { $0.id == "sra.desktop.menu.view" }),
           let dynItem = viewMenu.children.first(where: { $0.id == "sra.desktop.dynamic_resolution" }) {
            isDynamicResolution = dynItem.checked
        }
        refreshControls()
    }

    func setZoomToFitState(_ fit: Bool) {
        guard isZoomToFit != fit else { return }
        isZoomToFit = fit
        refreshControls()
    }

    func setControllingState(_ controlling: Bool) {
        guard isControlling != controlling else { return }
        isControlling = controlling
        refreshControls()
    }

    func setRemoteKeyboardState(_ enabled: Bool) {
        guard remoteKeyboardEnabled != enabled else { return }
        remoteKeyboardEnabled = enabled
        refreshControls()
    }

    func setPointerLockedState(_ locked: Bool) {
        guard isPointerLocked != locked else { return }
        isPointerLocked = locked
        refreshControls()
    }

    private func symbol(_ name: String, fallback: String = "square", description: String) -> NSImage {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: description)
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: description)
            ?? NSImage()
        img.isTemplate = true
        return img
    }

    private func configureModeControl() {
        modeControl.segmentCount = 3
        modeControl.trackingMode = .selectAny
        modeControl.segmentStyle = .automatic
        modeControl.target = self
        modeControl.action = #selector(modeSegmentClicked(_:))

        modeControl.setImage(symbol("cursorarrow.square", description: String(localized: "Control Screen")), forSegment: 0)
        modeControl.setImage(symbol("arrow.up.left.arrow.down.right.square", fallback: "arrow.up.left.and.arrow.down.right",
                                    description: String(localized: "Dynamic Resolution")), forSegment: 1)
        modeControl.setImage(symbol("display.2", fallback: "square.stack.3d.up",
                                    description: String(localized: "Select Display")), forSegment: 2)

        modeControl.setToolTip(String(localized: "Control Screen"), forSegment: 0)
        modeControl.setToolTip(String(localized: "Dynamic Resolution"), forSegment: 1)
        modeControl.setToolTip(String(localized: "Select Display"), forSegment: 2)
        for seg in 0..<3 { modeControl.setWidth(34, forSegment: seg) }
    }

    private func configureDesktopControl() {
        desktopControl.segmentCount = 3
        desktopControl.trackingMode = .momentary
        desktopControl.segmentStyle = .automatic
        desktopControl.target = self
        desktopControl.action = #selector(desktopSegmentClicked(_:))

        desktopControl.setImage(symbol("square.grid.3x3", description: String(localized: "Apps")), forSegment: 0)
        desktopControl.setImage(symbol("rectangle.3.group", description: String(localized: "Mission Control")), forSegment: 1)
        desktopControl.setImage(symbol("dock.rectangle", fallback: "menubar.dock.rectangle",
                                       description: String(localized: "Desktop")), forSegment: 2)

        desktopControl.setToolTip(String(localized: "Apps"), forSegment: 0)
        desktopControl.setToolTip(String(localized: "Mission Control"), forSegment: 1)
        desktopControl.setToolTip(String(localized: "Desktop"), forSegment: 2)
        for seg in 0..<3 { desktopControl.setWidth(34, forSegment: seg) }
    }

    private func configureZoomControl() {
        zoomControl.segmentCount = 3
        zoomControl.trackingMode = .momentary
        zoomControl.segmentStyle = .automatic
        zoomControl.target = self
        zoomControl.action = #selector(zoomSegmentClicked(_:))

        zoomControl.setImage(symbol("minus.magnifyingglass", description: String(localized: "Zoom Out")), forSegment: 0)
        zoomControl.setImage(symbol("1.magnifyingglass", fallback: "magnifyingglass",
                                    description: String(localized: "Actual Size")), forSegment: 1)
        zoomControl.setImage(symbol("plus.magnifyingglass", description: String(localized: "Zoom In")), forSegment: 2)

        zoomControl.setToolTip(String(localized: "Zoom Out"), forSegment: 0)
        zoomControl.setToolTip(String(localized: "Actual Size"), forSegment: 1)
        zoomControl.setToolTip(String(localized: "Zoom In"), forSegment: 2)
        for seg in 0..<3 { zoomControl.setWidth(32, forSegment: seg) }
    }

    private func configureAuxButtons() {
        zoomToFitButton.bezelStyle = .toolbar
        zoomToFitButton.setButtonType(.toggle)
        zoomToFitButton.image = symbol("arrow.up.left.and.down.right.magnifyingglass",
                                       fallback: "arrow.up.left.and.arrow.down.right",
                                       description: String(localized: "Zoom to Fit"))
        zoomToFitButton.imagePosition = .imageOnly
        zoomToFitButton.toolTip = String(localized: "Scale to fit window")
        zoomToFitButton.target = self
        zoomToFitButton.action = #selector(zoomToFitClicked)

        pointerLockButton.bezelStyle = .toolbar
        pointerLockButton.setButtonType(.toggle)
        pointerLockButton.image = symbol("cursorarrow.motionlines", fallback: "scope",
                                         description: String(localized: "Lock Pointer (Relative Mouse)"))
        pointerLockButton.imagePosition = .imageOnly
        pointerLockButton.toolTip = String(localized: "Lock Pointer (Relative Mouse · Ctrl+Option+Esc to unlock)")
        pointerLockButton.target = self
        pointerLockButton.action = #selector(pointerLockClicked)

        remoteKeyboardButton.bezelStyle = .toolbar
        remoteKeyboardButton.setButtonType(.toggle)
        remoteKeyboardButton.image = symbol("keyboard", description: String(localized: "Remote Keyboard"))
        remoteKeyboardButton.imagePosition = .imageOnly
        remoteKeyboardButton.toolTip = String(localized: "Keyboard Controls Remote Device")
        remoteKeyboardButton.target = self
        remoteKeyboardButton.action = #selector(remoteKeyboardClicked)
    }

    private func refreshControls() {
        modeControl.setSelected(isControlling, forSegment: 0)
        modeControl.setToolTip(
            isControlling ? String(localized: "Switch to Observe Mode") : String(localized: "Control Screen"),
            forSegment: 0
        )

        let canDynamic = isVirtualDisplay && isControlling
        modeControl.setEnabled(canDynamic, forSegment: 1)
        modeControl.setSelected(canDynamic && isDynamicResolution, forSegment: 1)
        if !isControlling {
            modeControl.setToolTip(String(localized: "Dynamic resolution is not available in observe mode"), forSegment: 1)
        } else if !isVirtualDisplay {
            modeControl.setToolTip(String(localized: "Dynamic resolution is available only while viewing the virtual display"), forSegment: 1)
        } else {
            modeControl.setToolTip(String(localized: "Dynamic Resolution"), forSegment: 1)
        }

        modeControl.setSelected(isVirtualDisplay, forSegment: 2)
        desktopControl.isEnabled = isControlling

        zoomToFitButton.state = isZoomToFit ? .on : .off
        pointerLockButton.isEnabled = isControlling
        pointerLockButton.state = (isControlling && isPointerLocked) ? .on : .off
        remoteKeyboardButton.state = remoteKeyboardEnabled ? .on : .off
    }

    @objc private func modeSegmentClicked(_ sender: NSSegmentedControl) {
        let segment = sender.selectedSegment
        switch segment {
        case 0:
            isControlling.toggle()
            refreshControls()
            onAction(.setControlling(isControlling))
        case 1:
            refreshControls()
            guard isVirtualDisplay && isControlling else { return }
            onAction(.toggleDynamicResolution)
        case 2:
            // Restore controlled selection state immediately before popping the menu
            refreshControls()
            showDisplayPopUpMenu(anchoredTo: sender)
        default:
            refreshControls()
        }
    }

    private func showDisplayPopUpMenu(anchoredTo control: NSSegmentedControl) {
        let menu = NSMenu(title: String(localized: "Displays"))
        let virtualItems = displays.filter(\.isVirtual)
        let physicalItems = displays.filter { !$0.isVirtual }

        for opt in virtualItems {
            let item = NSMenuItem(title: opt.title, action: #selector(displayMenuItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.actionID
            item.state = opt.checked ? .on : .off
            menu.addItem(item)
        }
        if !virtualItems.isEmpty && !physicalItems.isEmpty {
            menu.addItem(.separator())
        }
        for opt in physicalItems {
            let item = NSMenuItem(title: opt.title, action: #selector(displayMenuItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.actionID
            item.state = opt.checked ? .on : .off
            menu.addItem(item)
        }
        if isVirtualDisplay && isControlling {
            menu.addItem(.separator())
            let gather = NSMenuItem(title: String(localized: "Gather Main Display Windows"),
                                    action: #selector(gatherWindowsClicked), keyEquivalent: "")
            gather.target = self
            menu.addItem(gather)
        }
        let anchorX = max(0, control.bounds.width * 2.0 / 3.0)
        menu.popUp(positioning: nil, at: NSPoint(x: anchorX, y: control.bounds.minY - 4), in: control)
    }

    @objc private func displayMenuItemChosen(_ sender: NSMenuItem) {
        guard let actionID = sender.representedObject as? String else { return }
        onAction(.selectDisplay(actionID))
    }

    @objc private func desktopSegmentClicked(_ sender: NSSegmentedControl) {
        guard isControlling else { return }
        switch sender.selectedSegment {
        case 0: onAction(.systemAction("sra.desktop.action:launchpad"))
        case 1: onAction(.systemAction("sra.desktop.action:mission_control"))
        case 2: onAction(.systemAction("sra.desktop.action:show_desktop"))
        default: break
        }
    }

    @objc private func zoomSegmentClicked(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case 0: onAction(.zoomOut)
        case 1: onAction(.actualSize)
        case 2: onAction(.zoomIn)
        default: break
        }
    }

    @objc private func zoomToFitClicked() {
        onAction(.zoomToFit)
    }

    @objc private func pointerLockClicked() {
        guard isControlling else {
            refreshControls()
            return
        }
        isPointerLocked.toggle()
        refreshControls()
        onAction(.togglePointerLock(isPointerLocked))
    }

    @objc private func gatherWindowsClicked() {
        guard isVirtualDisplay && isControlling else { return }
        onAction(.gatherWindows)
    }

    @objc private func remoteKeyboardClicked() {
        remoteKeyboardEnabled.toggle()
        refreshControls()
        onAction(.toggleRemoteKeyboard(remoteKeyboardEnabled))
    }

    @objc private func syncClipboardClicked() {
        onAction(.syncClipboard)
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .flexibleSpace,
            ItemID.modeGroup,
            ItemID.desktopGroup,
            .flexibleSpace,
            ItemID.pointerLock,
            ItemID.zoomGroup,
            ItemID.zoomToFit,
        ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            ItemID.modeGroup,
            ItemID.desktopGroup,
            ItemID.pointerLock,
            ItemID.gatherWindows,
            ItemID.zoomGroup,
            ItemID.zoomToFit,
            ItemID.remoteKeyboard,
            ItemID.clipboard,
            .space,
            .flexibleSpace,
        ]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case ItemID.modeGroup:
            item.label = String(localized: "Control")
            item.paletteLabel = String(localized: "Control & Display")
            item.view = modeControl
        case ItemID.desktopGroup:
            item.label = String(localized: "Mission Control")
            item.paletteLabel = String(localized: "System Actions")
            item.view = desktopControl
        case ItemID.zoomGroup:
            item.label = String(localized: "Zoom")
            item.paletteLabel = String(localized: "Zoom")
            item.view = zoomControl
        case ItemID.zoomToFit:
            item.label = String(localized: "Zoom to Fit")
            item.paletteLabel = String(localized: "Zoom to Fit")
            item.toolTip = String(localized: "Scale to fit window")
            item.view = zoomToFitButton
        case ItemID.pointerLock:
            item.label = String(localized: "Lock Pointer")
            item.paletteLabel = String(localized: "Lock Pointer (Relative Mouse)")
            item.toolTip = String(localized: "Lock Pointer (Relative Mouse · Ctrl+Option+Esc to unlock)")
            item.view = pointerLockButton
        case ItemID.gatherWindows:
            item.label = String(localized: "Gather Windows")
            item.paletteLabel = String(localized: "Gather Main Display Windows")
            item.toolTip = String(localized: "Move open windows from the physical screen onto the virtual display")
            item.image = symbol("macwindow.on.rectangle", fallback: "rectangle.stack",
                                description: String(localized: "Gather Windows"))
            item.target = self
            item.action = #selector(gatherWindowsClicked)
        case ItemID.remoteKeyboard:
            item.label = String(localized: "Remote Keyboard")
            item.paletteLabel = String(localized: "Remote Keyboard")
            item.toolTip = String(localized: "Keyboard Controls Remote Device")
            item.view = remoteKeyboardButton
        case ItemID.clipboard:
            item.label = String(localized: "Clipboard")
            item.paletteLabel = String(localized: "Clipboard")
            item.toolTip = String(localized: "Sync Clipboard")
            item.image = symbol("arrow.trianglehead.2.clockwise.rotate.90.page.on.clipboard",
                                fallback: "doc.on.clipboard",
                                description: String(localized: "Clipboard"))
            item.target = self
            item.action = #selector(syncClipboardClicked)
        default:
            return nil
        }
        return item
    }
}
#endif
