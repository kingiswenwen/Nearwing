import AppKit

@MainActor final class DeviceTable: NSTableView {
    var openRow: (() -> Void)?
    var deleteRow: (() -> Void)?
    var context: ((Int) -> NSMenu?)?
    override func keyDown(with event: NSEvent) {
        guard selectedRow >= 0 else { return super.keyDown(with: event) }
        if (event.keyCode == 36 || event.keyCode == 76), event.modifierFlags.contains(.control) {
            guard !event.isARepeat, window?.firstResponder === self else { return }
            scrollRowToVisible(selectedRow)
            let cell = view(atColumn: 0, row: selectedRow, makeIfNecessary: true) as? DeviceCell
            cell?.more.performClick(nil)
            return
        }
        switch event.keyCode {
        case 36, 76: openRow?()
        case 51, 117:
            guard !event.isARepeat, window?.firstResponder === self else { return }
            deleteRow?()
        default: super.keyDown(with: event)
        }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let r = row(at: convert(event.locationInWindow, from: nil))
        guard r >= 0 else { return nil }
        selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        return context?(r)
    }
}

/// Keep the current destination visible while the field editor or menu
/// has focus. AppKit propagates the row background style to reusable cells.
@MainActor class WorkspaceSelectionRow: NSTableRowView {
    private var activeSelection = true
    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        isSelected && activeSelection ? .emphasized : .normal
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        WorkspaceStyle.followWindow(self, action: #selector(windowActivity(_:)))
        activeSelection = window?.isVisible != true || window?.isKeyWindow == true
    }

    @objc private func windowActivity(_ notification: Notification) {
        activeSelection = notification.name == NSWindow.didBecomeKeyNotification
        guard isSelected else { return }
        for view in subviews.compactMap({ $0 as? NSTableCellView }) {
            view.backgroundStyle = interiorBackgroundStyle
        }
        needsDisplay = true
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let area = bounds.insetBy(dx: 4, dy: 3)
        let fill = activeSelection ? WorkspaceStyle.selection : WorkspaceStyle.inactiveSelection
        WorkspaceStyle.box(area, WorkspaceStyle.selectionRadius, fill)
    }
}

enum PairStatus {
    case unknown, none, local, verified

    var label: String {
        switch self {
        case .unknown: "待确认"
        case .none: "未配对"
        case .local: "有密钥"
        case .verified: "已验证"
        }
    }

    var help: String {
        switch self {
        case .unknown: "暂时无法确认这台 Mac 上的配对记录。"
        case .none: "从「管理」中选「配对这台 Mac」开始配对。"
        case .local: "本机存有配对密钥，连接时还需对方验证。"
        case .verified: "对方已在当前会话验证这台 Mac 的配对签名。"
        }
    }
}

extension DevicePresence {
    var label: String {
        switch self {
        case .unknown: "未知"
        case .connecting: "连接中"
        case .online: "在线"
        case .offline: "上次离线"
        }
    }

    var help: String {
        switch self {
        case .unknown: "尚未确认对方是否在线。邻翼不会在后台探测收藏设备。"
        case .connecting: "正在连接，等待对方授权。"
        case .online: "当前会话已获准。"
        case .offline: "上次请求时服务器报告设备离线，重新连接可再确认。"
        }
    }
}

/// The header and reusable cells use the same trailing columns. Give the
/// remaining width to the name, including when the sidebar is collapsed.
@MainActor private struct DeviceColumns {
    let width: CGFloat
    var actions: CGFloat { width - 155 }
    var last: CGFloat { actions - (width >= 640 ? 103 : 70) }
    var pair: CGFloat { last - (width >= 640 ? 83 : 64) }
    var presence: CGFloat { pair - (width >= 640 ? 96 : 72) }
    var name: CGFloat { 52 }

    func position(_ status: NSTextField, _ pairing: NSTextField, _ time: NSTextField, y: CGFloat) {
        status.frame = NSRect(x: presence, y: y, width: pair - presence - 2, height: 18)
        pairing.frame = NSRect(x: pair, y: y, width: last - pair - 2, height: 18)
        time.frame = NSRect(x: last, y: y, width: actions - last - 2, height: 18)
    }
}

@MainActor final class DeviceListHeader: NSView {
    private let name = WorkspaceStyle.text("设备名称 / ID", 11, .medium, .secondaryLabelColor)
    private let status = WorkspaceStyle.text("在线状态", 11, .medium, .secondaryLabelColor)
    private let pairing = WorkspaceStyle.text("设备配对", 11, .medium, .secondaryLabelColor)
    private let last = WorkspaceStyle.text("最近连接", 11, .medium, .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        [name, status, pairing, last].forEach(addSubview)
        WorkspaceStyle.help(last, "本次启动以来，最近一次成功显示画面或读取文件列表的时间。退出后清除。")
        WorkspaceStyle.help(status, "根据连接结果更新。不会主动探测这些设备。")
        WorkspaceStyle.help(pairing, "有密钥表示本机有配对记录。对方在当前会话确认后才显示已验证。")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let columns = DeviceColumns(width: bounds.width)
        name.frame = NSRect(x: columns.name, y: 4, width: max(0, columns.presence - columns.name - 8), height: 18)
        columns.position(status, pairing, last, y: 4)
    }
}

@MainActor final class DeviceCell: NSTableCellView {
    private let glyph = NSImageView()
    private let alias = WorkspaceStyle.text("", 13, .semibold)
    private let number = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let status = WorkspaceStyle.text("", 12, .medium)
    let pairing = WorkspaceStyle.text("", 12, .regular)
    let recent = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let more = DeviceMenuButton("管理", symbol: "chevron.down", kind: .quiet)
    let open = WorkspaceButton("连接", kind: .plain)
    private(set) var device: Device?
    private var presence: DevicePresence = .unknown
    private var pair: PairStatus = .unknown
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if backgroundStyle != oldValue { updateColors() } }
    }
    var singleDevice = false {
        didSet {
            guard oldValue != singleDevice else { return }
            status.isHidden = singleDevice
            pairing.isHidden = singleDevice
            alias.font = .systemFont(ofSize: singleDevice ? 16 : 13, weight: .semibold)
            number.font = .monospacedDigitSystemFont(ofSize: singleDevice ? 13 : 11.5, weight: .regular)
            needsLayout = true
        }
    }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.imageScaling = .scaleProportionallyUpOrDown
        number.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        recent.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        more.imagePosition = .imageTrailing
        for view in [glyph, alias, number, status, pairing, recent, more, open] as [NSView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func populate(_ device: Device, presence: DevicePresence, pair: PairStatus, last: Date?, action: String) {
        self.device = device
        self.presence = presence
        self.pair = pair
        alias.stringValue = device.alias
        alias.toolTip = device.alias
        number.stringValue = Device.prettyID(device.id)
        number.toolTip = number.stringValue
        status.stringValue = presence.label
        status.setAccessibilityLabel("在线状态，" + presence.label)
        WorkspaceStyle.help(status, presence.help)
        pairing.stringValue = pair.label
        pairing.setAccessibilityLabel("设备配对，" + pair.label)
        WorkspaceStyle.help(pairing, pair.help)
        if let last {
            let parts = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: last)
            recent.stringValue = Calendar.current.isDateInToday(last)
                ? String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
                : String(format: "%02d/%02d", parts.month ?? 0, parts.day ?? 0)
            recent.toolTip = last.formatted(date: .abbreviated, time: .standard)
        } else {
            recent.stringValue = "—"
            recent.toolTip = "本次运行中尚未成功连接"
        }
        recent.setAccessibilityLabel("最近连接，" + (recent.toolTip ?? ""))
        recent.isHidden = singleDevice && last == nil
        if singleDevice && last != nil { recent.stringValue = "最近连接  " + recent.stringValue }
        open.rename(action)
        open.setAccessibilityLabel(action + " " + device.alias)
        more.setAccessibilityLabel("管理 " + device.alias)
        WorkspaceStyle.help(more, "配对、复制设备 ID、编辑设备或移除收藏。选中后也可按 ⌃↩。")
        let instruction = switch action {
        case "授权": "打开访问权限设置，允许请求文件传输。传文件时对方仍要同意。"
        case "设置": "先检查服务器和网络设置，保存后再从这里连接。"
        case "收发": "请求收发一个文件。等对方确认后再选择文件或保存位置。"
        default: "连接这台设备。已配对时会按保存的访问偏好发起请求。"
        }
        WorkspaceStyle.help(open, instruction)
        glyph.toolTip = presence.label + " · " + pair.label
        updateColors()
        needsLayout = true
        needsDisplay = true
    }

    private func updateColors() {
        let selected = backgroundStyle == .emphasized
        let normal: NSColor = selected ? WorkspaceStyle.selectedText : .labelColor
        let secondary: NSColor = selected ? WorkspaceStyle.selectedText : .secondaryLabelColor
        alias.textColor = normal
        number.textColor = secondary
        recent.textColor = secondary
        // The system's emphasized background forces white button titles,
        // even on yellow. Let the row supply the same ink as the sidebar.
        more.cell?.backgroundStyle = .normal
        open.cell?.backgroundStyle = .normal
        more.contentTintColor = selected ? nil : secondary
        more.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(.init(paletteColors: [secondary]))
        more.attributedTitle = NSAttributedString(string: more.title, attributes: [
            .foregroundColor: secondary, .font: NSFont.systemFont(ofSize: 13)
        ])
        // An emphasized row can tint a regular transparent bezel and its
        // label in the same colour. Give the action its own opaque surface.
        let buttonInk: NSColor = selected ? .black : singleDevice ? WorkspaceStyle.selectedText : normal
        open.bezelColor = selected ? .white : singleDevice ? WorkspaceStyle.accent : nil
        if #available(macOS 26, *) { open.tintProminence = selected || singleDevice ? .primary : .none }
        open.attributedTitle = NSAttributedString(string: open.title, attributes: [
            .foregroundColor: buttonInk,
            .font: NSFont.systemFont(ofSize: 13, weight: .medium)
        ])
        let stateColor: NSColor = switch presence {
        case .online: WorkspaceStyle.positive
        case .connecting: WorkspaceStyle.actionText
        case .offline: WorkspaceStyle.caution
        case .unknown: .secondaryLabelColor
        }
        status.textColor = selected ? normal : stateColor
        pairing.textColor = selected ? normal : pair == .verified ? WorkspaceStyle.positive : pair == .local ? normal : secondary
        glyph.image = WorkspaceStyle.icon("desktopcomputer", selected ? normal : WorkspaceStyle.actionText, size: singleDevice ? 25 : 17)
    }

    override func layout() {
        super.layout()
        let columns = DeviceColumns(width: bounds.width)
        let middle = bounds.midY
        if singleDevice {
            let w = bounds.width
            glyph.frame = NSRect(x: 23, y: middle - 14, width: 30, height: 28)
            more.frame = NSRect(x: w - 86, y: middle - 17, width: 72, height: 34)
            open.frame = NSRect(x: more.frame.minX - 98, y: middle - 17, width: 88, height: 34)
            recent.frame = NSRect(x: open.frame.minX - 134, y: middle - 10, width: 119, height: 20)
            let right = recent.isHidden ? open.frame.minX : recent.frame.minX
            let width = max(0, right - 84)
            alias.frame = NSRect(x: 70, y: middle - 22, width: width, height: 22)
            number.frame = NSRect(x: 70, y: middle + 3, width: width, height: 18)
            return
        }
        glyph.frame = NSRect(x: 16, y: middle - 10, width: 22, height: 20)
        let labelWidth = max(0, columns.presence - columns.name - 9)
        alias.frame = NSRect(x: columns.name, y: middle - 18, width: labelWidth, height: 18)
        number.frame = NSRect(x: columns.name, y: middle + 1, width: labelWidth, height: 16)
        columns.position(status, pairing, recent, y: middle - 9)
        more.frame = NSRect(x: bounds.width - 79, y: middle - 15, width: 69, height: 30)
        open.frame = NSRect(x: columns.actions, y: middle - 14, width: 64, height: 28)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if singleDevice {
            let color = backgroundStyle == .emphasized ? WorkspaceStyle.selectedText : WorkspaceStyle.accent
            WorkspaceStyle.box(NSRect(x: 16, y: bounds.midY - 22, width: 44, height: 44),
                               12, color.withAlphaComponent(0.11))
            return
        }
        WorkspaceStyle.edge.setFill()
        NSRect(x: 14, y: 0, width: max(0, bounds.width - 28), height: 0.5).fill()
    }
}
