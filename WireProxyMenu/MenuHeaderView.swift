import AppKit

/// The menu's first row, in the style of the system's Wi-Fi and Bluetooth
/// menus: app icon, name, a status line, and the connection toggle.
///
/// A custom view rather than plain rows because macOS 27 dims a disabled row
/// whatever its colors (the status dot would wash out), and because a control
/// inside a view leaves the menu open, so the status visibly changes after a
/// toggle. The icon anchors the block at a margin of its own, so its text
/// needn't line up with AppKit's row inset, which differs between releases.
final class MenuHeaderView: NSView {
    let toggle = ConnectionToggle()
    private let statusField = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 310, height: 50))
        autoresizingMask = [.width]

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.frame = NSRect(x: 12, y: 9, width: 32, height: 32)
        addSubview(icon)

        let title = NSTextField(labelWithString: "WireProxyMenu")
        title.font = .boldSystemFont(ofSize: 13)
        title.frame = NSRect(x: 50, y: 25, width: 180, height: 17)
        addSubview(title)

        statusField.lineBreakMode = .byTruncatingTail
        statusField.frame = NSRect(x: 50, y: 8, width: frame.width - 50 - 62, height: 16)
        statusField.autoresizingMask = [.width]
        addSubview(statusField)

        toggle.frame = NSRect(x: frame.width - 14 - 40, y: (frame.height - 24) / 2, width: 40, height: 24)
        toggle.autoresizingMask = [.minXMargin]
        addSubview(toggle)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Called on every menu tick; skips the redraw when nothing changed.
    func setStatus(_ status: NSAttributedString) {
        guard statusField.attributedStringValue != status else { return }
        statusField.attributedStringValue = status
    }
}

/// A drawn on/off switch. AppKit's NSSwitch renders in its inactive grey in a
/// menu bar app's menu (the app is never the active one); this one keeps the
/// accent color, like the switches in the system's own menus.
final class ConnectionToggle: NSControl {
    var isOn = false {
        didSet { if isOn != oldValue { needsDisplay = true } }
    }

    override var isEnabled: Bool {
        didSet { if isEnabled != oldValue { needsDisplay = true } }
    }

    private static let offTrack = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(0.22)
            : NSColor.black.withAlphaComponent(0.1)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 40, height: 24) }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 0, y: (bounds.height - 22) / 2, width: 40, height: 22)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if !isEnabled { NSGraphicsContext.current?.cgContext.setAlpha(0.4) }

        (isOn ? NSColor.controlAccentColor : Self.offTrack).setFill()
        NSBezierPath(roundedRect: track, xRadius: 11, yRadius: 11).fill()

        let knob = NSRect(x: isOn ? track.maxX - 20 : track.minX + 2, y: track.minY + 2, width: 18, height: 18)
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knob).fill()
    }

    // Acts on mouse-up inside, like AppKit's own controls. mouseDown is
    // claimed (not passed on) so the mouse-up comes back here.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        flip()
    }

    private func flip() {
        isOn.toggle()
        sendAction(action, to: target)
    }

    // A switch VoiceOver can read and press.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .switch }
    override func accessibilityLabel() -> String? { "Connection" }
    override func accessibilityValue() -> Any? { NSNumber(value: isOn) }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        flip()
        return true
    }
}
