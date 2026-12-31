import AppKit

@MainActor
final class AccessStrip: NSView {
    let name = WorkspaceStyle.text("这台 Mac", 14, .semibold)
    let detail = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let edit = WorkspaceButton("被控设置", symbol: "slider.horizontal.3", kind: .plain)
    let stop = WorkspaceButton("立即断开", kind: .danger)
    let copy = WorkspaceButton("", symbol: "doc.on.doc", kind: .link)
    let state = WorkspaceStyle.text("", 12, .medium)
    private let icon = NSImageView()
    private var color: NSColor { state.textColor ?? .secondaryLabelColor }
    private let iconBackdrop = CALayer()
    private let indicator = CALayer()
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.backgroundColor = WorkspaceStyle.surface.cgColor
        layer.cornerRadius = WorkspaceStyle.cardRadius
        layer.borderColor = WorkspaceStyle.edge.cgColor
        layer.borderWidth = 0.5
        if iconBackdrop.superlayer !== layer {
            layer.insertSublayer(iconBackdrop, at: 0)
            layer.insertSublayer(indicator, at: 0)
        }
        iconBackdrop.backgroundColor = WorkspaceStyle.accent.withAlphaComponent(0.09).cgColor
        iconBackdrop.cornerRadius = 12
        iconBackdrop.frame = NSRect(x: 17, y: 14, width: 44, height: 44)
        indicator.backgroundColor = color.cgColor
        indicator.cornerRadius = 3.5
        indicator.frame = NSRect(x: state.frame.minX - 11, y: 20, width: 7, height: 7)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.image = WorkspaceStyle.icon("lock.shield", WorkspaceStyle.actionText, size: 22)
        icon.imageScaling = .scaleProportionallyUpOrDown
        copy.setAccessibilityLabel("复制本机设备 ID")
        WorkspaceStyle.help(copy, "把本机 ID 放进剪贴板。只发给你认识的人，对方仍要通过验证。")
        for v in [icon, name, detail, state, edit, stop, copy] as [NSView] { addSubview(v) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    func show(_ access: LocalAccess, device: String, hasServer: Bool) {
        let available = (hasServer || access.direct) && access.enabled
        let id = available ? access.shareableID : nil
        name.stringValue = device.isEmpty ? "这台 Mac" : device
        name.toolTip = name.stringValue
        let warning = hasServer && !available ? access.warning : nil
        state.stringValue = available ? access.status : (warning == nil ? "被控已关闭" : "被控已停止")
        if !available && warning == nil {
            state.textColor = .secondaryLabelColor
        } else if warning != nil || (!access.listening && !access.connected) {
            state.textColor = WorkspaceStyle.caution
        } else {
            state.textColor = access.connected ? WorkspaceStyle.danger : WorkspaceStyle.positive
        }
        state.toolTip = access.detail
        detail.font = id == nil ? .systemFont(ofSize: 12) : .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        detail.textColor = id == nil ? .secondaryLabelColor : .labelColor
        detail.stringValue =
            id.map { "本机 ID   " + Device.prettyID($0) }
            ?? warning ?? (available ? access.detail : "开启后可从其他设备访问这台 Mac")
        detail.toolTip = warning ?? (id == nil ? access.detail : detail.stringValue)
        detail.lineBreakMode = id == nil ? .byTruncatingTail : .byTruncatingMiddle
        copy.isHidden = id == nil
        stop.isHidden = !available
        stop.rename(access.connected ? (access.awaiting ? "拒绝请求" : "立即断开") : "停止被控")
        WorkspaceStyle.help(edit, "决定谁可以访问这台 Mac、能看哪个屏幕。只连接别人的电脑时，建议保持被控关闭。")
        WorkspaceStyle.help(stop, access.connected
            ? (access.awaiting ? "拒绝这次来访，对方无法进入。" : "立即结束当前会话，对方会停止接收画面和操作这台 Mac。")
            : "停止接收来访请求，同时取消恢复待机。需要时可在被控设置重新打开。")
        needsLayout = true
        needsDisplay = true
    }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 25, y: 23, width: 28, height: 26)
        let w = bounds.width
        edit.frame = NSRect(x: w - 126, y: 20, width: 110, height: 32)
        stop.frame = NSRect(x: edit.frame.minX - 94, y: 20, width: 86, height: 32)
        let start: CGFloat = 71
        let end = (stop.isHidden ? edit : stop).frame.minX - 12
        let gap: CGFloat = 18
        // Provide space for the text cell's drawing insets at fractional backing scales.
        func width(_ field: NSTextField) -> CGFloat { ceil(field.intrinsicContentSize.width) + 10 }
        let stateWidth = min(175, width(state))
        let nameWidth = min(end - start - stateWidth - gap, width(name))
        name.frame = NSRect(x: start, y: 13, width: max(0, nameWidth), height: 21)
        state.frame = NSRect(x: name.frame.maxX + gap, y: 15, width: stateWidth, height: 19)
        let details = max(0, end - start - (copy.isHidden ? 0 : 34))
        detail.frame = NSRect(x: start, y: 37, width: min(details, width(detail)), height: 21)
        copy.frame = NSRect(x: detail.frame.maxX + 3, y: 35, width: 30, height: 26)
    }
    override func draw(_ dirtyRect: NSRect) {
        WorkspaceStyle.box(bounds.insetBy(dx: 0.5, dy: 0.5), WorkspaceStyle.cardRadius, WorkspaceStyle.surface, stroke: WorkspaceStyle.edge)
        WorkspaceStyle.box(
            NSRect(x: 17, y: 14, width: 44, height: 44), 12, WorkspaceStyle.accent.withAlphaComponent(0.09))
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: state.frame.minX - 11, y: 20, width: 7, height: 7)).fill()
    }
}

@MainActor final class ConnectionBar: NSView {
    override var isFlipped: Bool { true }
    var files = false
}

/// With one result, show the two status values and their explanations once,
/// immediately below the device. Multiple results use the table's columns.
@MainActor final class DeviceNotes: NSView {
    override var isFlipped: Bool { true }
    private let divider = NSBox()
    private let separator = NSBox()
    private let titles = (0..<2).map { _ in WorkspaceStyle.text("", 13, .semibold) }
    private let descriptions = (0..<2).map { _ in NSTextField(wrappingLabelWithString: "") }
    private let symbols = [NSImageView(), NSImageView()]

    override init(frame: NSRect) {
        super.init(frame: frame)
        for rule in [divider, separator] {
            rule.boxType = .separator
            addSubview(rule)
        }
        for index in titles.indices {
            descriptions[index].font = .systemFont(ofSize: 12)
            descriptions[index].textColor = .secondaryLabelColor
            symbols[index].setAccessibilityElement(false)
            addSubview(titles[index])
            addSubview(descriptions[index])
            addSubview(symbols[index])
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ device: Device, presence: DevicePresence, pairing: PairStatus, hasServer: Bool) {
        let state = presence == .unknown ? "未确认" : presence.label
        titles[0].stringValue = "在线状态  ·  " + state
        titles[1].stringValue = "设备配对  ·  " + (pairing == .local ? "本机有记录" : pairing.label)
        let statusColor: NSColor = switch presence {
        case .online: WorkspaceStyle.positive
        case .offline: WorkspaceStyle.caution
        case .connecting: WorkspaceStyle.actionText
        case .unknown: WorkspaceStyle.actionText
        }
        symbols[0].image = WorkspaceStyle.icon("antenna.radiowaves.left.and.right", statusColor)
        symbols[1].image = WorkspaceStyle.icon(pairing == .verified ? "checkmark.shield.fill" : "shield",
                                             pairing == .verified ? WorkspaceStyle.positive : WorkspaceStyle.actionText)
        descriptions[0].stringValue = hasServer
            ? (presence == .unknown ? "连接时确认对方是否在线。" : presence.help)
            : "先设置服务器，再导入离线收藏。"
        descriptions[1].stringValue = hasServer
            ? (pairing == .local ? "连接时仍需对方验证本机密钥。" : pairing.help)
            : "收藏保存在本机，配对需对方确认。"
        for (index, title) in titles.enumerated() {
            title.setAccessibilityLabel(device.alias + "，" + title.stringValue)
            WorkspaceStyle.help(title, index == 0 ? presence.help : pairing.help)
        }
    }

    override func layout() {
        super.layout()
        guard !isHidden, bounds.height > 0 else { return }
        let w = bounds.width
        let inset: CGFloat = 16
        let mid = floor(w / 2)
        let top: CGFloat = 14
        divider.frame = NSRect(x: inset, y: 0, width: w - 2 * inset, height: 1)
        separator.frame = NSRect(x: mid, y: top, width: 1, height: bounds.height - 2 * top)
        for i in titles.indices {
            let x = CGFloat(i) * mid + 27
            let textWidth = mid - 71 - inset
            symbols[i].frame = NSRect(x: x, y: top, width: 24, height: 19)
            titles[i].frame = NSRect(x: x + 44, y: top, width: textWidth, height: 19)
            descriptions[i].frame = NSRect(x: x + 44, y: top + 22, width: textWidth, height: 35)
        }
    }
}

@MainActor final class WorkspaceView: NSView {
    weak var deviceMenu: DeviceMenuOverlay?
    static let initialSize = NSSize(width: 904, height: 564)
    override var isFlipped: Bool { true }
    let sidebar = WorkspaceSidebar(frame: NSRect(origin: .zero, size: .init(width: WorkspaceStyle.rail, height: initialSize.height)))
    var navigation: [WorkspaceButton] { sidebar.navigation }
    var guide: WorkspaceButton { sidebar.guide }
    private let listBackground = WorkspaceStyle.card()
    private let connectionBackground = WorkspaceStyle.card()
    private let connectionSymbol = NSImageView()
    private let dropBorder = NSBox()
    let header = DeviceListHeader()
    let notes = DeviceNotes()
    let hero = ConnectionBar()
    let title = WorkspaceStyle.text("", 17, .semibold)
    let detail = WorkspaceStyle.text("", 13, .regular, .secondaryLabelColor)
    let primary = WorkspaceButton("", kind: .primary)
    let secondary = WorkspaceButton("导入配置", symbol: "square.and.arrow.down", kind: .secondary)
    let deviceID = CenteredTextField()
    let hint = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let fastPreview = WorkspaceButton("离线预览 1080p · 60 帧", symbol: "play.circle", kind: .link)
    let direct = WorkspaceButton("按地址连接", symbol: "link", kind: .secondary)
    let incoming = WorkspaceButton("来访文件请求", symbol: "tray.and.arrow.down", kind: .secondary)
    let access = AccessStrip()
    let table = DeviceTable()
    let scroll = NSScrollView()
    let search = NSSearchField()
    let section = WorkspaceStyle.text("我的设备", 16, .semibold)
    let add = WorkspaceButton("添加设备", symbol: "plus", kind: .plain)
    let emptyTitle = WorkspaceStyle.text("", 14, .medium)
    let emptyHint = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let emptyIcon = NSImageView()
    let clearSearch = WorkspaceButton("清除搜索", kind: .link)
    let localImport = WorkspaceButton("导入离线收藏", symbol: "square.and.arrow.down", kind: .link)
    let offlineHint = WorkspaceStyle.text("", 13, .regular, .secondaryLabelColor)
    let meter = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let warning = WorkspaceStyle.text("无法读取设置，请前往设置检查。", 12, .medium, WorkspaceStyle.caution)
    var showBook = false
    var ready = false
    var onConfigDrop: ((URL) -> Void)?
    private var dropActive = false { didSet { dropBorder.isHidden = !dropActive } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for background in [connectionBackground, listBackground] {
            background.titlePosition = .noTitle
            background.setAccessibilityElement(false)
            addSubview(background)
        }
        connectionSymbol.setAccessibilityElement(false)
        hero.addSubview(connectionSymbol)
        dropBorder.boxType = .custom
        dropBorder.borderColor = WorkspaceStyle.accent
        dropBorder.fillColor = .clear
        dropBorder.borderWidth = 3
        dropBorder.cornerRadius = 18
        dropBorder.isHidden = true
        warning.isHidden = true
        hero.wantsLayer = true
        access.wantsLayer = true
        registerForDraggedTypes([.fileURL])
        for item in [
            hero, access, section, search, add, header, scroll, notes, emptyIcon, emptyTitle, emptyHint, warning,
            clearSearch, offlineHint, localImport, meter,
        ] as [NSView] { addSubview(item) }
        addSubview(dropBorder)
        for item in [title, detail, primary, secondary, deviceID, hint, fastPreview, direct, incoming] as [NSView] {
            hero.addSubview(item)
        }
        deviceID.font = .monospacedDigitSystemFont(ofSize: 16, weight: .medium)
        deviceID.usesSingleLineMode = true
        deviceID.placeholderString = "输入对方的设备 ID"
        deviceID.setAccessibilityLabel("远程设备 ID")
        deviceID.identifier = .init("remote-device-id")
        primary.identifier = .init("connect-or-setup")
        primary.pointSize = 14
        fastPreview.pointSize = 12
        for link in [fastPreview, localImport] { link.alignment = .right }
        WorkspaceStyle.help(incoming, "返回对方发来的文件请求。没有待处理请求时打开本机被控设置。")
        WorkspaceStyle.help(direct, "两台 Mac 在同一网络时，用地址和端口直接连接（⌘J）。")
        WorkspaceStyle.help(fastPreview, "用生成的画面试试 1080p 和每秒 60 帧，不录屏、不联网，也不改动设置。")
        WorkspaceStyle.help(deviceID, "填对方给你的设备 ID，再按回车选择验证方式。这里不会自动收藏。")
        WorkspaceStyle.help(add, "把名称和设备 ID 存在这台 Mac。不会发起连接或授予权限。")
        WorkspaceStyle.help(search, "按名称或 ID 筛选收藏。清空搜索即可查看全部设备。")
        WorkspaceStyle.help(clearSearch, "清空搜索条件，重新显示所有收藏。")
        secondary.pointSize = 14
        search.placeholderString = "搜索名称或设备 ID"
        search.setAccessibilityLabel("搜索收藏设备")
        search.identifier = .init("device-search")
        emptyIcon.imageScaling = .scaleProportionallyUpOrDown
        emptyTitle.alignment = .center
        emptyHint.alignment = .center
        emptyIcon.image = WorkspaceStyle.icon("star", WorkspaceStyle.accent, size: 26)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = WorkspaceStyle.cardRadius - 1
        scroll.layer?.masksToBounds = true
        let column = NSTableColumn(identifier: .init("device"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 48
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.backgroundColor = WorkspaceStyle.surface
        table.setAccessibilityLabel("收藏的设备")
        scroll.documentView = table
        WorkspaceStyle.help(localImport, "把离线时的收藏复制到当前服务器列表，保留原来的收藏，跳过重复设备。")
        emptyIcon.setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let compact = bounds.height < 600
        let x: CGFloat = bounds.width < 645 ? 18 : 24
        let width = max(0, bounds.width - 2 * x)
        let end = x + width
        let top = safeAreaInsets.top + (compact ? 12 : 22) + (warning.isHidden ? 0 : 24)
        let gap: CGFloat = compact ? 14 : 20
        warning.frame = NSRect(x: x, y: safeAreaInsets.top + 9, width: width, height: 20)
        access.frame = NSRect(x: x, y: bounds.height - gap - 72, width: width, height: 72)
        let heroHeight: CGFloat = (compact ? 94 : 114) + (ready ? 0 : 24)
        hero.frame = NSRect(x: x, y: top, width: width, height: heroHeight)
        connectionBackground.frame = hero.frame
        connectionBackground.isHidden = showBook
        layoutConnection(width, compact: compact)
        let sectionTop = showBook ? top : hero.frame.maxY + gap
        section.frame = NSRect(x: x, y: sectionTop + 4, width: section.fittingSize.width + 4, height: 23)
        meter.frame = NSRect(x: section.frame.maxX + 6, y: sectionTop + 7, width: 44, height: 18)
        add.frame = NSRect(x: end - 108, y: sectionTop, width: 108, height: 30)
        let fieldWidth = min(260, max(120, add.frame.minX - meter.frame.maxX - 20))
        search.frame = NSRect(x: add.frame.minX - fieldWidth - 10, y: sectionTop, width: fieldWidth, height: 30)
        let trailing: CGFloat = localImport.isHidden ? 0 : 154
        offlineHint.frame = NSRect(x: x, y: sectionTop + 41, width: width - trailing, height: 20)
        localImport.frame = NSRect(x: end - 150, y: sectionTop + 34, width: 150, height: 32)
        let y = sectionTop + (showBook ? 77 : compact ? 40 : 46)
        let available = max(0, access.frame.minY - gap - y)
        let inset: CGFloat = header.isHidden ? 2 : 30
        let count = min(CGFloat(table.numberOfRows), floor((available - inset) / table.rowHeight))
        let rows = max(0, count) * table.rowHeight
        let listHeight = scroll.isHidden ? min(available, compact ? 156 : 202) : rows + inset
        notes.isHidden = scroll.isHidden || table.numberOfRows != 1
        let notesHeight: CGFloat = notes.isHidden ? 0 : min(width < 768 ? 86 : 74, max(0, available - listHeight))
        notes.frame = NSRect(x: x, y: y + listHeight, width: width, height: notesHeight)
        listBackground.frame = NSRect(x: x, y: y, width: width, height: listHeight + notesHeight)
        // Keep a live stop button fixed while searching or resizing the list.
        // When sharing is off, let the local controls follow the last row.
        if access.stop.isHidden {
            access.frame.origin.y = min(access.frame.minY, listBackground.frame.maxY + gap)
        }
        dropBorder.frame = bounds.insetBy(dx: 2, dy: 2)
        scroll.frame = NSRect(x: x + 1, y: y + inset - 1, width: width - 2, height: rows)
        header.frame = NSRect(x: x + 1, y: y + 2, width: scroll.contentSize.width, height: 27)
        if let column = table.tableColumns.first { column.width = scroll.contentSize.width }
        let middle = floor(listBackground.frame.midY)
        let center = floor(listBackground.frame.midX)
        emptyIcon.frame = NSRect(x: center - 18, y: middle - 50, width: 36, height: 36)
        emptyTitle.frame = NSRect(x: x + 8, y: middle - 4, width: width - 16, height: 21)
        emptyHint.frame = NSRect(x: x + 8, y: middle + 22, width: width - 16, height: 20)
        clearSearch.frame = NSRect(x: center - 54, y: middle + 21, width: 108, height: 30)
    }

    func updatePrimary() {
        let value = deviceID.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = (try? Device(id: value, alias: "临时设备")) != nil
        primary.isEnabled = !ready || valid
        guard ready else { return }
        let invalid = !value.isEmpty && !valid
        title.stringValue = invalid ? "请输入 6–16 位数字或自定义 ID" : (hero.files ? "发起传输" : "快速连接")
        title.textColor = invalid ? WorkspaceStyle.caution : .labelColor
    }

    func showIncoming(_ access: LocalAccess) {
        WorkspaceStyle.apply(access.hasIncomingFile ? .primary : .secondary, to: incoming)
        if !access.hasIncomingFile {
            incoming.bezelColor = WorkspaceStyle.accent
            if #available(macOS 26, *) { incoming.tintProminence = .secondary }
        }
        incoming.rename(access.hasIncomingFile ? "查看来访请求" : "设置文件接收")
        incoming.symbol = access.hasIncomingFile ? "tray.full" : "tray.and.arrow.down"
        WorkspaceStyle.help(incoming, access.hasIncomingFile
            ? "回到对方发来的文件请求。" : "打开本机被控设置。只传文件时可以选「仅收发文件」。")
    }

    func setConnectionSymbol(_ symbol: String) {
        connectionSymbol.image = WorkspaceStyle.icon(symbol, WorkspaceStyle.actionText, size: 17)
    }

    private func layoutConnection(_ width: CGFloat, compact: Bool) {
        let inset: CGFloat = compact ? 14 : 20
        let top: CGFloat = compact ? 11 : 18
        let end = width - inset
        connectionSymbol.frame = NSRect(x: inset, y: top + 1, width: 23, height: 21)
        let titleWidth = min(255, width - inset * 2 - 225)
        title.frame = NSRect(x: inset + 30, y: top, width: titleWidth, height: 23)
        let hintStart = title.frame.maxX + 8
        hint.frame = NSRect(x: hintStart, y: top + 2, width: end - hintStart, height: 20)
        hint.alignment = .right
        detail.frame = NSRect(x: inset, y: top + 28, width: end - inset, height: 20)
        let y = hero.bounds.height - (compact ? 12 : 18) - WorkspaceStyle.actionHeight
        let alternate: CGFloat = hero.files ? 144 : 136
        let actionWidth: CGFloat = hero.files ? 124 : 108
        let actionX = end - alternate - 10 - actionWidth
        let entry = NSRect(x: inset, y: y + 1, width: actionX - inset - 10, height: WorkspaceStyle.actionHeight - 2)
        deviceID.frame = entry
        primary.frame = NSRect(x: ready ? actionX : inset, y: y, width: ready ? actionWidth : 135, height: WorkspaceStyle.actionHeight)
        secondary.frame = NSRect(x: inset + 145, y: y, width: 130, height: WorkspaceStyle.actionHeight)
        fastPreview.frame = NSRect(x: end - 190, y: y + 5, width: 190, height: 30)
        let alternative = NSRect(x: end - alternate, y: y, width: alternate, height: WorkspaceStyle.actionHeight)
        direct.frame = alternative
        incoming.frame = alternative
    }

    private func configuration(from sender: NSDraggingInfo) -> URL? {
        guard
            let urls = sender.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]) as? [URL], urls.count == 1,
            ServerExchange.supports(urls[0])
        else { return nil }
        return urls[0]
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropActive = configuration(from: sender) != nil && sender.draggingSourceOperationMask.contains(.copy)
        return dropActive ? .copy : []
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropActive = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropActive = false
        guard let url = configuration(from: sender), let onConfigDrop else { return false }
        onConfigDrop(url)
        return true
    }
}
