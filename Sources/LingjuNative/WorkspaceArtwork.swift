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
    var shareableID: String? { enabled && !direct && (listening || connected) ? id : nil }
}

@MainActor enum WorkspaceStyle {
    // The same geometry is used by the flipped workspace and the settings sidebar.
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
    static func tint(_ light: Int, _ dark: Int) -> NSColor {
        NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? ink(dark) : ink(light)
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
    enum Style { case navigation, primary, secondary, plain, link, quiet, danger, server }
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
        case .server:
            if #available(macOS 26, *) { borderShape = .capsule }
            lineBreakMode = .byTruncatingMiddle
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

    override func draw(_ dirtyRect: NSRect) {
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

/// An unboxed connection area. Only the small device drawing needs a backing
/// store. The illustration is decorative and never conveys connection state.
@MainActor final class ConnectionCard: NSView {
    let artwork = DeviceArtwork()
    var files = false { didSet { artwork.files = files } }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        artwork.wantsLayer = true
        artwork.setAccessibilityElement(false)
        addSubview(artwork)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = min(236, max(0, bounds.width - 384))
        artwork.isHidden = width < 144
        artwork.frame = NSRect(x: bounds.width - width, y: 0, width: width, height: bounds.height)
    }
}

@MainActor final class DeviceArtwork: NSView {
    var files = false { didSet { if files != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func updateLayer() {
        guard let layer, !bounds.isEmpty else { return }
        let density = min(3, max(1, window?.backingScaleFactor ?? 2))
        let width = Int(ceil(bounds.width * density)), height = Int(ceil(bounds.height * density))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: density, y: -density)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        draw(bounds)
        NSGraphicsContext.restoreGraphicsState()
        layer.contents = bitmap.makeImage()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
        let scale = min(bounds.width / 236, bounds.height / 156)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: bounds.midX - 118 * scale, y: bounds.midY - 78 * scale)
        context.scaleBy(x: scale, y: scale)
        let ink = WorkspaceStyle.ink
        let edge = WorkspaceStyle.tint(0xB8C8D7, 0x7A8C9E)
        let shell = WorkspaceStyle.tint(0xE3EAF1, 0x485667)
        let back = NSRect(x: 14, y: 16, width: 152, height: 103)
        let front = NSRect(x: 108, y: 69, width: 112, height: 69)

        func screen(_ rect: NSRect, ocean: Bool) {
            context.saveGState()
            context.setShadow(offset: .init(width: 0, height: -4), blur: 11, color: ink(0x092447, 0.14).cgColor)
            WorkspaceStyle.box(rect, 9, shell, stroke: edge)
            context.restoreGState()
            context.saveGState()
            let glass = rect.insetBy(dx: 4, dy: 4)
            NSBezierPath(roundedRect: glass, xRadius: 6, yRadius: 6).addClip()
            context.translateBy(x: glass.minX, y: glass.minY)
            context.scaleBy(x: glass.width / 160, y: glass.height / 100)
            let colors = ocean ? [0xB0FFEB, 0x30DBCC, 0x00B5B0, 0x046D92] : [0xACDFFF, 0x55AFFF, 0x2478FA, 0x1933C4]
            let area = NSRect(x: 0, y: 0, width: 160, height: 100)
            NSGradient(starting: ink(colors[0], 1), ending: ink(colors[2], 1))?.draw(in: area, angle: 68)
            for i in 0...1 {
                let wave = NSBezierPath()
                let y = CGFloat(i * 22)
                wave.move(to: .init(x: -4, y: 49 + y))
                wave.curve(to: .init(x: 168, y: -12 + y), controlPoint1: .init(x: 62, y: 112 + y),
                           controlPoint2: .init(x: 80, y: 0 + y))
                wave.line(to: .init(x: 168, y: 102))
                wave.line(to: .init(x: -4, y: 102))
                wave.close()
                NSGradient(starting: ink(colors[i + 1], 1), ending: ink(colors[i + 2], 1))?.draw(in: wave, angle: 15)
            }
            NSGradient(starting: ink(colors[3], 0), ending: ink(colors[3], 0.8))?.draw(in: area, angle: 82)
            context.restoreGState()
        }
        WorkspaceStyle.box(NSRect(x: 77, y: 110, width: 26, height: 25), 3, edge)
        WorkspaceStyle.box(NSRect(x: 62, y: 132, width: 56, height: 4), 2, shell, stroke: edge)
        screen(back, ocean: false)
        screen(front, ocean: true)
        WorkspaceStyle.box(NSRect(x: 100, y: 135, width: 128, height: 6), 3, shell, stroke: edge)
        let circle = NSRect(x: 82, y: 54, width: 46, height: 46)
        context.setShadow(offset: .init(width: 0, height: -3), blur: 9, color: ink(0x002C63, 0.22).cgColor)
        WorkspaceStyle.box(circle, 23, NSColor.white)
        context.setShadow(offset: .zero, blur: 0, color: nil)
        let mark = files ? "folder.fill" : "arrow.left.arrow.right"
        if let icon = WorkspaceStyle.icon(mark, ink(0x1368DA, 1), size: 20, weight: .semibold) {
            icon.draw(in: .init(x: circle.midX - icon.size.width / 2, y: circle.midY - icon.size.height / 2,
                                width: icon.size.width, height: icon.size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}
