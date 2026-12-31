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
    static let margin: CGFloat = 28
    static let navigationHeight: CGFloat = 34
    static let navigationStep: CGFloat = 38
    static let cardRadius: CGFloat = 14
    static let heading = NSFont.systemFont(ofSize: 22, weight: .semibold)
    static let canvas = adaptive(0xF5F5F7, 0x1E1E20)
    static let sidebar = NSColor.quaternaryLabelColor
    static let surface = adaptive(0xFFFFFF, 0x303033)
    static let edge = NSColor.separatorColor
    static let accent = NSColor.controlAccentColor
    static let selection = NSColor.controlAccentColor.withAlphaComponent(0.14)
    static let positive = adaptive(0x147547, 0x62DA94)
    static let danger = adaptive(0xBC2832, 0xFF908B)
    static let caution = adaptive(0x915003, 0xFFBA68)

    static func navigationFrame(top: CGFloat, index: Int) -> NSRect {
        NSRect(x: 16, y: top + CGFloat(index) * navigationStep, width: rail - 32, height: navigationHeight)
    }

    static func help(_ view: NSView, _ message: String) {
        view.toolTip = message
        view.setAccessibilityHelp(message)
    }

    // Keep the material behind the controls so their existing responder chains,
    // focus rings and accessibility order are independent of the OS version.
    static func sidebarMaterial(in container: NSView) {
        material(in: container, radius: 20, sidebar: true)
    }

    static func glass(in container: NSView, radius: CGFloat) {
        material(in: container, radius: radius, sidebar: false)
    }

    private static func material(in container: NSView, radius: CGFloat, sidebar: Bool) {
        let inset: CGFloat = sidebar ? 8 : 0
        let rect = NSRect(x: inset, y: inset, width: max(0, container.bounds.width - 2 * inset),
                          height: max(0, container.bounds.height - 2 * inset))
        let background: NSView
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: rect)
            glass.cornerRadius = radius
            glass.contentView = NSView(frame: glass.bounds)
            background = glass
        } else {
            let blur = NSVisualEffectView(frame: rect)
            blur.material = sidebar ? .sidebar : .popover
            blur.blendingMode = sidebar ? .behindWindow : .withinWindow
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
    let kind: Style
    var symbol: String { didSet { updateSymbol() } }
    var chosen = false {
        didSet {
            guard oldValue != chosen else { return }
            setAccessibilitySelected(chosen)
            contentTintColor = chosen ? .controlAccentColor : .labelColor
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
        bezelStyle = .push
        font = .systemFont(ofSize: pointSize)
        switch kind {
        case .navigation:
            isBordered = false
            alignment = .left
            contentTintColor = .labelColor
            pointSize = 14
        case .primary, .secondary:
            controlSize = .large
            if kind == .primary {
                bezelColor = .controlAccentColor
                if #available(macOS 26, *) { tintProminence = .primary }
            }
        case .plain: break
        case .danger:
            bezelColor = WorkspaceStyle.danger
            hasDestructiveAction = true
        case .link, .quiet:
            isBordered = false
            contentTintColor = kind == .link ? .linkColor : .secondaryLabelColor
        }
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
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    // Inactive windows otherwise render the principal action just like a
    // secondary push button. Keep NSButton's target, keyboard and focus handling.
    private func drawPrimary() {
        let color = bezelColor ?? .controlAccentColor
        let fill = isHighlighted ? color.blended(withFraction: 0.18, of: .black) ?? color : color
        let rect = bounds.insetBy(dx: 1, dy: 1)
        WorkspaceStyle.box(rect, rect.height / 2, fill)
        let rgb = fill.usingColorSpace(.sRGB)
        let light = rgb.map { $0.redComponent * 0.299 + $0.greenComponent * 0.587 + $0.blueComponent * 0.114 } ?? 0
        let ink: NSColor = light > 0.61 ? .black : .white
        let label = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: pointSize, weight: .semibold), .foregroundColor: ink,
        ])
        let icon = WorkspaceStyle.icon(symbol, ink, size: pointSize - 1, weight: .semibold)
        let offset = icon.map { $0.size.width + 6 } ?? 0
        let start = (bounds.midX - (label.size().width + offset) / 2).rounded()
        if let icon {
            icon.draw(in: NSRect(origin: NSPoint(x: start, y: (bounds.midY - icon.size.height / 2).rounded()), size: icon.size),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        label.draw(at: .init(x: start + offset, y: (bounds.midY - label.size().height / 2).rounded()))
    }

    override func draw(_ dirtyRect: NSRect) {
        if (kind == .primary || kind == .danger) && isEnabled { drawPrimary(); return }
        if isBordered { super.draw(dirtyRect); return }
        if isEnabled && (chosen || hovered || isHighlighted) {
            let fill = chosen ? WorkspaceStyle.selection : NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.13 : 0.06)
            WorkspaceStyle.box(bounds, min(12, bounds.height / 2), fill)
        }
        guard kind == .navigation else { super.draw(dirtyRect); return }
        let ink: NSColor = !isEnabled ? .disabledControlTextColor : (chosen ? .controlAccentColor : .labelColor)
        func drawText(_ value: String, _ font: NSFont, _ color: NSColor, x: CGFloat) {
            let text = NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color])
            text.draw(at: NSPoint(x: x, y: (bounds.midY - text.size().height / 2).rounded()))
        }
        if let icon = WorkspaceStyle.icon(symbol, ink, size: 15, weight: chosen ? .semibold : .regular) {
            let scale = min(1, 20 / max(icon.size.width, icon.size.height))
            let size = NSSize(width: icon.size.width * scale, height: icon.size.height * scale)
            icon.draw(in: NSRect(x: 22 - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        drawText(title, .systemFont(ofSize: pointSize, weight: chosen ? .semibold : .regular),
                 ink, x: symbol.isEmpty ? 12 : 40)
        if !shortcut.isEmpty {
            drawText(shortcut, .systemFont(ofSize: 11), .secondaryLabelColor, x: bounds.maxX - 33)
        }
    }
}
