import AppKit

enum WorkspacePage: Int, CaseIterable {
    case desktop, transfer, devices
    var title: String {
        switch self {
        case .desktop: "远程桌面"
        case .transfer: "文件传输"
        case .devices: "我的设备"
        }
    }
    var symbol: String {
        switch self {
        case .desktop: "display"
        case .transfer: "folder"
        case .devices: "star"
        }
    }
}

enum WorkspaceIntent: Equatable {
    case setup, network, permissions, desktop, files, devices
    init(page: WorkspacePage, settings: ClientSettings) {
        if page == .devices {
            self = .devices
        } else if settings.server == nil {
            self = .setup
        } else if settings.connection.proxy != .direct {
            self = .network
        } else if page == .transfer {
            self = settings.access.files ? .files : .permissions
        } else {
            self = .desktop
        }
    }
}

struct LocalAccess: Equatable {
    var id: String?
    var enabled = false
    var listening = false
    var connected = false
    var awaiting = false
    var status = "未开启被控"
    var detail = "允许其他设备访问这台 Mac"
    var warning: String?
    var direct = false
    var hasIncomingFile = false
    var shareableID: String? { enabled && !direct && (listening || connected) ? id : nil }
}

@MainActor enum WorkspaceStyle {
    // Both sidebars use the same base width and navigation height.
    static let rail: CGFloat = 196
    static let navigationHeight: CGFloat = 34
    static let actionHeight: CGFloat = 40
    static let cardRadius: CGFloat = 14
    static let heading = NSFont.systemFont(ofSize: 22, weight: .semibold)
    static let canvas = adaptive(0xF5F5F7, 0x1E1E20)
    static let surface = adaptive(0xFFFFFF, 0x303033)
    static let edge = NSColor.separatorColor
    static let accent = NSColor.controlAccentColor
    static let selection = accent
    // Keep a visible neutral selection after an appearance change, even
    // while the window is behind another one. Cache no resolved label tint.
    static let inactiveSelection = adaptive(0xD5D5D8, 0x505055)
    // The alternate table label is white even with a yellow system accent.
    // Keep the fill identical to native controls and adapt only the foreground.
    static let selectedText = accentForeground(onSelection: true)
    static let actionText = accentForeground(onSelection: false)
    static let selectionRadius: CGFloat = 10
    static let positive = adaptive(0x147547, 0x62DA94)
    static let danger = NSColor.systemRed
    static let caution = adaptive(0x915003, 0xFFBA68)

    private static func accentForeground(onSelection: Bool) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = NSColor.controlAccentColor.usingColorSpace(.sRGB)
            }
            guard let rgb = resolved else { return .labelColor }
            let brightness = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
            if onSelection { return brightness > 0.6 ? .black : .white }

            // Retain the accent hue for small symbols and borderless actions.
            // Light tints need shade on paper and dark tints need lift at night.
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if dark && brightness < 0.56 {
                return rgb.blended(withFraction: (0.56 - brightness) / (1 - brightness), of: .white) ?? rgb
            }
            if !dark && brightness > 0.36 {
                return rgb.blended(withFraction: (brightness - 0.36) / brightness, of: .black) ?? rgb
            }
            return rgb
        }
    }

    /// Use the same native bezel for actions in forms, sheets and toolbars.
    /// A visual role never assigns a Return shortcut or changes the target.
    static func apply(_ role: WorkspaceButton.Style, to button: NSButton) {
        (button as? WorkspaceButton)?.kind = role
        button.bezelStyle = .push
        button.imageHugsTitle = true
        button.isBordered = ![.navigation, .link, .quiet].contains(role)
        button.hasDestructiveAction = role == .danger
        if #available(macOS 26, *) { button.borderShape = .capsule }
        updateTint(role, on: button)
    }

    static func updateTint(_ role: WorkspaceButton.Style, on button: NSButton) {
        // Explicitly remove the tint on disabled actions. Otherwise AppKit
        // can leave a faded blue label on a blue default button.
        let prominent = button.isEnabled && (role == .primary || role == .danger)
        button.bezelColor = prominent ? (role == .danger ? danger : accent) : nil
        if #available(macOS 26, *) {
            button.tintProminence = prominent ? .primary : .none
        }
        switch role {
        case .link: button.contentTintColor = button.isEnabled ? actionText : .labelColor
        case .quiet: button.contentTintColor = .secondaryLabelColor
        case .navigation: button.contentTintColor = .labelColor
        default: button.contentTintColor = nil
        }
    }

    // Custom sidebar and table selections follow the same window activation
    // changes as native switches. Moving focus to another field in the same
    // window must not make the chosen destination look unselected.
    static func followWindow(_ view: NSView, action: Selector) {
        let center = NotificationCenter.default
        for event in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            center.removeObserver(view, name: event, object: nil)
            if let window = view.window {
                center.addObserver(view, selector: action, name: event, object: window)
            }
        }
    }

    static func configure(_ picker: NSSegmentedControl) {
        // Automatic role can choose the neutral tab material for a picker.
        if #available(macOS 27, *) { picker.role = .valueSelection }
        picker.segmentStyle = .rounded
        picker.segmentDistribution = .fillEqually
        picker.selectedSegmentBezelColor = selection
    }

    static func configureAccessPresets(_ picker: NSSegmentedControl) {
        configure(picker)
        picker.controlSize = .large
        for (index, symbol) in ["eye", "briefcase", "keyboard"].enumerated() {
            picker.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), forSegment: index)
        }
    }

    /// Keep the brand, section labels and navigation rows aligned when
    /// switching between the workspace and settings at the same height.
    static func layoutSidebar(in view: NSView, brand: BrandHeader,
                              groups: [(NSTextField, [WorkspaceButton])]) {
        let width = view.bounds.width
        let top = max(view.safeAreaInsets.top, 48)
        let compact = view.bounds.height - top < 490
        brand.frame = NSRect(x: 13, y: top, width: width - 26, height: 56)
        var y = brand.frame.maxY + (compact ? 3 : 14)
        for (heading, rows) in groups {
            heading.frame = NSRect(x: 24, y: y, width: width - 42, height: 17)
            y += 20
            for button in rows {
                button.frame = NSRect(x: 10, y: y, width: width - 20, height: navigationHeight)
                y += navigationHeight + (compact ? 0 : 3)
            }
            y += compact ? 7 : 14
        }
    }

    static func help(_ view: NSView, _ message: String) {
        view.toolTip = message
        view.setAccessibilityHelp(message)
    }

    // Keep the material behind the controls so their existing responder chains,
    // focus rings and accessibility order are independent of the OS version.
    static func glass(in container: NSView, radius: CGFloat) {
        let rect = container.bounds
        let background: NSView
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: rect)
            glass.cornerRadius = radius
            glass.contentView = NSView(frame: glass.bounds)
            background = glass
        } else {
            let blur = NSVisualEffectView(frame: rect)
            blur.material = .popover
            blur.blendingMode = .withinWindow
            blur.wantsLayer = true
            blur.layer?.cornerRadius = radius
            blur.layer?.cornerCurve = .continuous
            blur.layer?.masksToBounds = true
            background = blur
        }
        background.autoresizingMask = [.width, .height]
        background.setAccessibilityElement(false)
        container.addSubview(background, positioned: .below, relativeTo: nil)
    }

    static func card() -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = cardRadius
        box.borderWidth = 0.5
        box.borderColor = edge
        box.fillColor = surface
        return box
    }

    static func ink(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
    static func adaptive(_ light: Int, _ dark: Int) -> NSColor {
        let day = ink(light), night = ink(dark)
        return NSColor(name: nil) { mode in
            mode.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
        }
    }
    static func icon(_ name: String, _ color: NSColor, size: CGFloat = 16, weight: NSFont.Weight = .medium)
        -> NSImage?
    {
        guard !name.isEmpty else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }
    static func box(_ rect: NSRect, _ radius: CGFloat, _ fill: NSColor, stroke: NSColor? = nil) {
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        fill.setFill()
        shape.fill()
        if let stroke {
            stroke.setStroke()
            shape.lineWidth = 1
            shape.stroke()
        }
    }
    static func text(
        _ caption: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular,
        _ color: NSColor = .labelColor
    ) -> NSTextField {
        let label = NSTextField(labelWithString: caption)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        return label
    }
}

/// Let AppKit size the glyphs, handle focus, press feedback and tint buttons.
/// Sidebar rows have a separate selection background and trailing shortcut.
@MainActor class WorkspaceButton: NSButton {
    enum Style { case navigation, primary, secondary, plain, link, quiet, danger }
    fileprivate(set) var kind: Style
    override var isEnabled: Bool {
        didSet {
            if !isEnabled { hovered = false }
            if oldValue != isEnabled { WorkspaceStyle.updateTint(kind, on: self) }
        }
    }
    var symbol: String { didSet { updateSymbol() } }
    var chosen = false {
        didSet {
            guard oldValue != chosen else { return }
            setAccessibilitySelected(chosen)
            contentTintColor = chosen ? WorkspaceStyle.selectedText : .labelColor
            font = .systemFont(ofSize: pointSize, weight: chosen ? .semibold : .regular)
            needsDisplay = true
        }
    }
    var shortcut = "" { didSet { needsDisplay = true } }
    var pointSize: CGFloat = 13 { didSet { font = .systemFont(ofSize: pointSize) } }
    private var hovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(_ title: String, symbol: String = "", kind: Style, target: AnyObject? = nil, action: Selector? = nil) {
        self.kind = kind
        self.symbol = symbol
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        setButtonType(.momentaryPushIn)
        if kind == .primary || kind == .secondary { controlSize = .large }
        if kind == .navigation {
            alignment = .left
            pointSize = 14
        }
        font = .systemFont(ofSize: pointSize)
        WorkspaceStyle.apply(kind, to: self)
        updateSymbol()
        if !title.isEmpty { setAccessibilityLabel(title) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func rename(_ value: String) {
        title = value
        setAccessibilityLabel(value)
        updateSymbol()
    }

    private func updateSymbol() {
        image = symbol.isEmpty ? nil : NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        imagePosition = image == nil ? .noImage : title.isEmpty ? .imageOnly : .imageLeading
        symbolConfiguration = .init(pointSize: kind == .navigation ? 15 : 13, weight: .medium)
    }

    private var activeSelection = true
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !isBordered else { return }
        hovered = false
        WorkspaceStyle.followWindow(self, action: #selector(windowActivity(_:)))
        activeSelection = window?.isVisible != true || window?.isKeyWindow == true
    }

    @objc private func windowActivity(_ notification: Notification) {
        activeSelection = notification.name == NSWindow.didBecomeKeyNotification
        if !activeSelection { hovered = false }
        if chosen { needsDisplay = true }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard !isBordered else { return }
        if let tracking { removeTrackingArea(tracking) }
        let zone = NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(zone)
        tracking = zone
    }
    override func mouseEntered(with event: NSEvent) { hovered = isEnabled }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        if isBordered { super.draw(dirtyRect); return }
        if isEnabled && (chosen || hovered || isHighlighted) {
            let selectedFill = activeSelection ? WorkspaceStyle.selection : WorkspaceStyle.inactiveSelection
            let fill = chosen ? selectedFill : NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.13 : 0.06)
            WorkspaceStyle.box(bounds, min(WorkspaceStyle.selectionRadius, bounds.height / 2), fill)
            if chosen && isHighlighted {
                WorkspaceStyle.box(bounds, WorkspaceStyle.selectionRadius, .black.withAlphaComponent(0.12))
            }
        }
        guard kind == .navigation else { super.draw(dirtyRect); return }
        let ink: NSColor = !isEnabled ? .disabledControlTextColor : (chosen && activeSelection ? WorkspaceStyle.selectedText : .labelColor)
        func drawText(_ value: String, _ font: NSFont, _ color: NSColor, x: CGFloat) {
            let text = NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color])
            text.draw(at: NSPoint(x: x, y: (bounds.midY - text.size().height / 2).rounded()))
        }
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: chosen ? .semibold : .regular)
            .applying(.init(paletteColors: [ink]))
        if let icon = image?.withSymbolConfiguration(config) {
            let scale = min(1, 20 / max(icon.size.width, icon.size.height))
            let size = NSSize(width: icon.size.width * scale, height: icon.size.height * scale)
            icon.draw(in: NSRect(x: 22 - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        drawText(title, .systemFont(ofSize: pointSize, weight: chosen ? .semibold : .regular),
                 ink, x: image == nil ? 12 : 40)
        if !shortcut.isEmpty {
            drawText(shortcut, .systemFont(ofSize: 11), chosen ? ink : .secondaryLabelColor, x: bounds.maxX - 33)
        }
    }
}
