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
        // Sized from the width: the header's 40pt switch draws a 40×22 track
        // with an 18pt knob; a row's smaller switch scales down with it.
        let trackHeight = (bounds.width * 0.55).rounded()
        let track = NSRect(x: 0, y: ((bounds.height - trackHeight) / 2).rounded(), width: bounds.width, height: trackHeight)
        let knobSize = trackHeight - 4
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if !isEnabled { NSGraphicsContext.current?.cgContext.setAlpha(0.4) }

        (isOn ? NSColor.controlAccentColor : Self.offTrack).setFill()
        NSBezierPath(roundedRect: track, xRadius: trackHeight / 2, yRadius: trackHeight / 2).fill()

        let knob = NSRect(x: isOn ? track.maxX - knobSize - 2 : track.minX + 2, y: track.minY + 2,
                          width: knobSize, height: knobSize)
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

    func flip() {
        isOn.toggle()
        sendAction(action, to: target)
    }

    // A switch VoiceOver can read and press.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .switch }
    /// What VoiceOver calls the switch.
    var label = "Connection"
    override func accessibilityLabel() -> String? { label }
    override func accessibilityValue() -> Any? { NSNumber(value: isOn) }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        flip()
        return true
    }
}

/// A menu row with a label and a small switch, for app settings. A view, like
/// the header, so the menu stays open and the switch visibly flips. Clicking
/// anywhere on the row flips it.
final class SwitchRowView: NSView {
    let toggle = ConnectionToggle()
    private let titleField = NSTextField(labelWithString: "")

    /// Where AppKit starts row text when the menu has a state column (the
    /// checked config row gives it one); measured on macOS 27.
    static let textInset: CGFloat = 27

    init(title: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 310, height: 24))
        autoresizingMask = [.width]

        titleField.font = .menuFont(ofSize: 0)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.frame = NSRect(x: Self.textInset, y: 3, width: frame.width - Self.textInset - 64, height: 17)
        titleField.autoresizingMask = [.width]
        addSubview(titleField)

        toggle.label = title
        toggle.frame = NSRect(x: frame.width - 19 - 32, y: 2, width: 32, height: 20)
        toggle.autoresizingMask = [.minXMargin]
        addSubview(toggle)
        setTitle(title)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setTitle(_ title: String) {
        if titleField.stringValue != title { titleField.stringValue = title }
    }

    // The whole row is the target: mouseDown claimed so the mouse-up comes here.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard toggle.isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        toggle.flip()
    }
}
