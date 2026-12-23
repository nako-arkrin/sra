import AppKit
import UniformTypeIdentifiers

enum MacDeviceModel {
    static let local: String? = {
        var bytes = [CChar](repeating: 0, count: 64)
        var size = bytes.count
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return nil }
        return validated(String(cString: bytes))
    }()

    static func validated(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 48,
              value.range(of: #"^(?:Mac[A-Za-z]*|iMac[A-Za-z]*)[0-9]+,[0-9]+$"#,
                          options: .regularExpression) != nil else { return nil }
        return value
    }

    @MainActor static func icon(_ type: UTType?) -> NSImage? {
        guard let type else {
            return NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "Mac")
        }
        // Prefer the local .icns to avoid the placeholder returned while
        // IconServices resolves a device type. Look up only declared Apple IDs.
        if type.identifier.hasPrefix("com.apple.") {
            let root = URL(fileURLWithPath: "/System/Library/CoreServices/CoreTypes.bundle/Contents")
            let bundles = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Library"),
                                                                       includingPropertiesForKeys: nil)) ?? []
            for folder in [root] + bundles.map({ $0.appendingPathComponent("Contents") }) {
                let file = folder.appendingPathComponent("Resources").appendingPathComponent(type.identifier + ".icns")
                if FileManager.default.fileExists(atPath: file.path), let image = NSImage(contentsOf: file) { return image }
            }
        }
        return NSWorkspace.shared.icon(for: type)
    }

    static func type(_ model: String?) -> UTType? {
        guard let code = validated(model),
              let type = UTType(tag: code, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"),
                                conformingTo: nil), type.isDeclared else { return nil }
        return type
    }
}

struct FirstWindowTransition {
    private var claimed = false

    // Start the loading window slightly inset, then reveal the real window
    // around the same center. Keep the final frame pixel-aligned.
    static func loadingFrame(for target: NSRect) -> NSRect {
        target.insetBy(dx: (target.width * 0.03).rounded(), dy: (target.height * 0.03).rounded())
    }

    mutating func claim(isChild: Bool) -> Bool {
        guard !isChild, !claimed else { return false }
        claimed = true
        return true
    }
}

private final class EntryBlur: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class WaitingFrameIndicator: NSView {
    private let background = CAGradientLayer()
    private let wallpaper = CALayer()
    private let shade = CAGradientLayer()
    private let caption = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let highlight = NSTextField(labelWithString: "")
    private let sweep = CAGradientLayer()
    private let device = NSImageView()
    private let deviceType: UTType?
    private let title = NSTextField(labelWithString: String(localized: "Connection Failed"))
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: String(localized: "Connect"), target: nil, action: nil)
    private var retry: (() -> Void)?
    private(set) var showing = false
    private(set) var interrupted = false
    var failed: Bool { retry != nil }

    init(preview: Data?, name: String, model: String?, appName: String = "") {
        deviceType = MacDeviceModel.type(model)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(white: 0.115, alpha: 1).cgColor
        background.colors = [0x525980, 0x262343, 0x5962A0, 0x131937, 0x6379A6].map { rgb in
            NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1).cgColor
        }
        background.startPoint = CGPoint(x: 0.25, y: 1)
        background.endPoint = CGPoint(x: 0.7, y: 0)
        layer?.addSublayer(background)
        wallpaper.contents = WallpaperPreview.image(preview)
        wallpaper.contentsGravity = .resizeAspectFill
        wallpaper.magnificationFilter = .linear
        background.addSublayer(wallpaper)
        shade.colors = [0.47, 0.56, 0.40].map { NSColor(white: 0, alpha: $0).cgColor }
        background.addSublayer(shade)
        let type = deviceType
        let label = name.isEmpty ? (type?.localizedDescription ?? "Mac") : name
        caption.stringValue = appName.isEmpty ? "" : label
        nameLabel.stringValue = appName.isEmpty ? label : appName
        highlight.stringValue = nameLabel.stringValue
        device.imageScaling = .scaleProportionallyUpOrDown
        for field in [caption, nameLabel, highlight, title, detail] {
            field.alignment = .center
            field.textColor = .white
            field.isSelectable = false
            field.isEditable = false
            if field !== detail { field.lineBreakMode = .byTruncatingTail }
            addSubview(field)
        }
        caption.textColor = .white.withAlphaComponent(0.58)
        nameLabel.textColor = .white.withAlphaComponent(0.41)
        highlight.wantsLayer = true
        highlight.setAccessibilityElement(false)
        sweep.colors = [0.0, 0.08, 1.0, 1.0, 0.08, 0.0].map { NSColor(white: 1, alpha: $0).cgColor }
        sweep.locations = [0, 0.29, 0.42, 0.58, 0.71, 1]
        highlight.layer?.mask = sweep
        device.setAccessibilityLabel(type?.localizedDescription ?? "Mac")
        addSubview(device)
        button.target = self
        button.action = #selector(connect)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 1).cgColor
        button.layer?.cornerRadius = 18
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 14, weight: .semibold)
        ])
        addSubview(button)
        isHidden = true
    }

    func updateWallpaper(_ bytes: Data) {
        guard let image = WallpaperPreview.image(bytes) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wallpaper.contents = image
        if interrupted && !failed { background.isHidden = false }
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, failed, button.frame.contains(convert(point, from: superview)) else { return nil }
        return button
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        background.frame = bounds
        wallpaper.frame = bounds
        shade.frame = bounds
        let w = bounds.width, h = bounds.height
        let desired = min(32, max(13, min(h * 0.13, w * 0.092)))
        let measured = (nameLabel.stringValue as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: desired, weight: .bold)
        ]).width
        let size = max(13, min(desired, desired * (w * 0.89) / max(1, measured)))
        caption.font = .systemFont(ofSize: max(11, size / 2), weight: .medium)
        nameLabel.font = .systemFont(ofSize: size, weight: .bold)
        highlight.font = nameLabel.font
        caption.frame = CGRect(x: w * 0.05, y: bounds.midY + size * 0.34, width: w * 0.90, height: size * 0.8)
        nameLabel.frame = CGRect(x: w * 0.05, y: bounds.midY - size * (caption.stringValue.isEmpty ? 0.64 : 0.96), width: w * 0.90, height: size * 1.28)
        highlight.frame = nameLabel.frame
        sweep.frame = highlight.bounds
        let scale = min(1, max(0.55, (h - 42) / 250))
        let y = max(6, (h - 235 * scale) / 2 - 6)
        button.frame = CGRect(x: bounds.midX - 40, y: y, width: 80, height: 36)
        title.font = .systemFont(ofSize: max(14, 19 * scale), weight: .bold)
        detail.font = .systemFont(ofSize: max(11, 13 * scale), weight: .medium)
        detail.frame = CGRect(x: w * 0.08, y: y + 42, width: w * 0.84, height: 62 * scale)
        title.frame = CGRect(x: 0, y: detail.frame.maxY + 5 * scale, width: w, height: 26 * scale)
        device.frame = CGRect(x: bounds.midX - 50 * scale, y: title.frame.maxY + 12 * scale,
                              width: 100 * scale, height: 86 * scale)
        CATransaction.commit()
    }

    func showInterruption(retry: (() -> Void)? = nil) {
        interrupted = true
        title.stringValue = retry == nil ? String(localized: "Reconnecting…") : String(localized: "Connection Failed")
        showDevice(retry == nil ? caption.stringValue :
            String(localized: "Connection interrupted. Check that the remote Mac is awake and sharing."), retry: retry)
    }

    func fail(_ reason: String, retry: @escaping () -> Void) {
        interrupted = false
        title.stringValue = String(localized: "Connection Failed")
        showDevice(reason, retry: retry)
    }

    private func showDevice(_ reason: String, retry: (() -> Void)?) {
        if device.image == nil { device.image = MacDeviceModel.icon(deviceType) }
        self.retry = retry
        detail.stringValue = reason
        showing = true
        isHidden = false
        alphaValue = 1
        updateMotion()
    }

    @objc private func connect() {
        let action = retry
        if interrupted { showInterruption() } else { show(true) }
        action?()
    }

    // Blur the local composited window, including hardware video. No frame
    // readback or second network request is needed for the reveal.
    private func reveal() {
        guard let parent = superview else { return }
        let veil = EntryBlur(frame: parent.bounds)
        veil.autoresizingMask = [.width, .height]
        veil.blendingMode = .withinWindow
        veil.material = .underWindowBackground
        veil.state = .active
        parent.addSubview(veil, positioned: .below, relativeTo: self)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.36
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0, 0.28, 1)
            veil.animator().alphaValue = 0
        } completionHandler: {
            Task { @MainActor in veil.removeFromSuperview() }
        }
    }

    func show(_ visible: Bool, revealFrame: Bool = false) {
        guard showing != visible || failed || interrupted else { return }
        interrupted = false
        retry = nil
        showing = visible
        if !visible, revealFrame, window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency { reveal() }
            sweep.removeAllAnimations()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                animator().alphaValue = 0
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, !self.showing else { return }
                    self.isHidden = true
                }
            }
        } else {
            isHidden = !visible
            alphaValue = 1
            updateMotion()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMotion()
    }

    private func updateMotion() {
        sweep.removeAllAnimations()
        let showsDevice = failed || interrupted
        background.isHidden = failed || (interrupted && wallpaper.contents == nil)
        for view in [caption, nameLabel, highlight] { view.isHidden = showsDevice }
        for view in [device, title, detail] { view.isHidden = !showsDevice }
        button.isHidden = !failed
        device.layer?.removeAnimation(forKey: "reconnecting")
        guard window != nil, showing else { return }
        if showsDevice {
            if interrupted, !failed, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                device.wantsLayer = true
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1
                pulse.toValue = 0.55
                pulse.autoreverses = true
                pulse.duration = 0.9
                pulse.repeatCount = .infinity
                device.layer?.add(pulse, forKey: "reconnecting")
            }
            return
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            highlight.layer?.mask = nil
            return
        }
        highlight.layer?.mask = sweep
        let light = CABasicAnimation(keyPath: "transform.translation.y")
        light.fromValue = -54
        light.toValue = 54
        light.duration = 1.9
        light.repeatCount = .infinity
        sweep.add(light, forKey: "scan")
    }
}
