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
        iconBackdrop.cornerRadius = 11
        iconBackdrop.frame = NSRect(x: 13, y: 16, width: 40, height: 40)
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
        icon.image = WorkspaceStyle.icon("desktopcomputer", WorkspaceStyle.accent, size: 22)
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
        icon.frame = NSRect(x: 19, y: 23, width: 28, height: 26)
        let w = bounds.width
        edit.frame = NSRect(x: w - 126, y: 20, width: 110, height: 32)
        stop.frame = NSRect(x: edit.frame.minX - 94, y: 20, width: 86, height: 32)
        let start: CGFloat = 63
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
        copy.frame = NSRect(x: detail.frame.maxX + 3, y: 32, width: 30, height: 29)
    }
    override func draw(_ dirtyRect: NSRect) {
        WorkspaceStyle.box(bounds.insetBy(dx: 0.5, dy: 0.5), WorkspaceStyle.cardRadius, WorkspaceStyle.surface, stroke: WorkspaceStyle.edge)
        WorkspaceStyle.box(
            NSRect(x: 13, y: 16, width: 40, height: 40), 11, WorkspaceStyle.accent.withAlphaComponent(0.09))
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: state.frame.minX - 11, y: 20, width: 7, height: 7)).fill()
    }
}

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

// Use a light selection behind the row's own action colors. A system-blue
// selection otherwise obscures the blue connect button in the key window.
@MainActor final class DeviceRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        var area = bounds
        area.size.width = min(bounds.width, visibleRect.width)
        area = area.insetBy(dx: 4, dy: 3)
        WorkspaceStyle.box(area, 9, isEmphasized ? WorkspaceStyle.selection : WorkspaceStyle.sidebar,
                           stroke: isEmphasized ? WorkspaceStyle.accent : WorkspaceStyle.edge)
    }
}

@MainActor final class DeviceCell: NSTableCellView {
    private let glyph = NSImageView()
    private let alias = WorkspaceStyle.text("", 14, .medium)
    private let number = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    private let recent = WorkspaceStyle.text("本次已连接", 12, .medium, .secondaryLabelColor)
    let more = DeviceMenuButton("管理", symbol: "chevron.down", kind: .quiet)
    let open = WorkspaceButton("连接", symbol: "arrow.up.right", kind: .link)
    var device: Device?
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.image = WorkspaceStyle.icon("desktopcomputer", WorkspaceStyle.accent, size: 19)
        recent.alignment = .center
        recent.toolTip = "仅表示本次运行中连接过这台设备"
        number.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        for view in [glyph, alias, number, recent, more, open] as [NSView] { addSubview(view) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    func populate(_ device: Device, recent: Bool, action: String) {
        self.device = device
        alias.stringValue = device.alias
        alias.toolTip = device.alias
        number.stringValue = "ID  " + Device.prettyID(device.id)
        self.recent.isHidden = !recent
        open.rename(action)
        open.setAccessibilityLabel(action + " " + device.alias)
        more.setAccessibilityLabel("管理 " + device.alias)
        WorkspaceStyle.help(more, "复制设备 ID、编辑设备或移除收藏。选中后也可按 ⌃↩。")
        let instruction = switch action {
        case "授权": "打开访问权限设置，允许请求文件传输。传文件时对方仍要同意。"
        case "设置": "先检查服务器和网络设置，保存后再从这里连接。"
        case "传文件": "请求收发一个文件。等对方确认后再选择文件或保存位置。"
        default: "连接这台设备。已配对时会按保存的访问偏好发起请求。"
        }
        WorkspaceStyle.help(open, instruction)
        number.toolTip = number.stringValue
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        glyph.frame = NSRect(x: 19, y: (h - 24) / 2, width: 26, height: 24)
        more.frame = NSRect(x: w - 88, y: (h - 32) / 2, width: 74, height: 32)
        open.frame = NSRect(x: more.frame.minX - 92, y: (h - 32) / 2, width: 84, height: 32)
        recent.frame = NSRect(x: open.frame.minX - 94, y: (h - 18) / 2, width: 84, height: 18)
        let labelWidth = max(0, (recent.isHidden ? open.frame : recent.frame).minX - 74)
        alias.frame = NSRect(x: 62, y: h / 2 - 20, width: labelWidth, height: 20)
        number.frame = NSRect(x: 62, y: h / 2 + 1, width: labelWidth, height: 19)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        WorkspaceStyle.box(NSRect(x: 14, y: bounds.midY - 18, width: 36, height: 36), 10,
                           WorkspaceStyle.accent.withAlphaComponent(0.08))
        WorkspaceStyle.edge.setFill()
        NSRect(x: 62, y: bounds.maxY - 0.5, width: max(0, bounds.width - 78), height: 0.5).fill()
    }
}

@MainActor final class WorkspaceView: NSView {
    weak var deviceMenu: DeviceMenuOverlay?
    private static let deviceRowHeight: CGFloat = 60
    private static let listTop: CGFloat = 298
    private static let listBottom: CGFloat = 112
    static let initialSize = NSSize(width: 936, height: listTop + 2 + 4 * deviceRowHeight + listBottom)

    override var isFlipped: Bool { true }
    private let railView = NSView(frame: NSRect(x: 0, y: 0, width: WorkspaceStyle.rail, height: initialSize.height))
    private let listBackground = WorkspaceStyle.card()
    private let dropBorder = NSBox()

    private var listFrame: NSRect {
        let top = sectionY + 42
        let bottom = showBook ? 24 : Self.listBottom
        return NSRect(x: rail + margin, y: top, width: bounds.width - rail - 2 * margin,
                      height: max(0, bounds.height - top - bottom))
    }

    private let brand = BrandHeader(frame: .zero)
    private let linkTitle = WorkspaceStyle.text("连接", 12, .medium, .secondaryLabelColor)
    private let localTitle = WorkspaceStyle.text("本机", 12, .medium, .secondaryLabelColor)
    let navigation = WorkspacePage.allCases.map { WorkspaceButton($0.title, symbol: $0.symbol, kind: .navigation) }
    let host = WorkspaceButton("被控设置", symbol: "lock.shield", kind: .navigation)
    let preview = WorkspaceButton("画面预览", symbol: "macwindow", kind: .navigation)
    let benchmark = WorkspaceButton("性能测评", symbol: "waveform.path.ecg", kind: .navigation)
    let preferences = WorkspaceButton("设置", symbol: "gearshape", kind: .navigation)
    let help = WorkspaceButton("", symbol: "questionmark.circle", kind: .quiet)
    let heading = NSTextField(labelWithString: "")
    let directory = WorkspaceButton("未配置服务器", symbol: "server.rack", kind: .server)
    let hero = ConnectionCard()
    let title = WorkspaceStyle.text("", 20, .semibold)
    let detail = WorkspaceStyle.text("", 13, .regular, .secondaryLabelColor)
    let primary = WorkspaceButton("", kind: .primary)
    let secondary = WorkspaceButton("导入配置", symbol: "square.and.arrow.down", kind: .secondary)
    let deviceID = NSTextField()
    let hint = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let fastPreview = WorkspaceButton("离线预览 1080p · 60 帧", symbol: "play.circle", kind: .link)
    let access = AccessStrip()
    let table = DeviceTable()
    let scroll = NSScrollView()
    let search = NSSearchField()
    let section = WorkspaceStyle.text("我的设备", 17, .semibold)
    let add = WorkspaceButton("添加设备", symbol: "plus", kind: .plain)
    let emptyTitle = WorkspaceStyle.text("", 14, .medium)
    let emptyHint = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let emptyIcon = NSImageView()
    let clearSearch = WorkspaceButton("清除搜索", kind: .link)
    let localImport = WorkspaceButton("导入离线收藏", symbol: "square.and.arrow.down", kind: .link)
    let offlineHint = WorkspaceStyle.text("", 13, .regular, .secondaryLabelColor)
    let meter = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    let guide = WorkspaceButton("新手引导", symbol: "book", kind: .navigation)
    let direct = WorkspaceButton("按地址连接", symbol: "point.3.connected.trianglepath.dotted", kind: .navigation)
    private let rule = NSBox()
    private let bottomRule = NSBox()
    var showBook = false
    var ready = false
    var onConfigDrop: ((URL) -> Void)?
    private var dropActive = false { didSet { dropBorder.isHidden = !dropActive } }
    private let rail = WorkspaceStyle.rail
    private var sectionY: CGFloat { showBook ? 110 : Self.listTop - 42 }
    private let margin = WorkspaceStyle.margin

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        railView.frame.size.height = bounds.height
        railView.autoresizingMask = [.height]
        WorkspaceStyle.sidebarMaterial(in: railView)
        addSubview(railView)
        listBackground.titlePosition = .noTitle
        addSubview(listBackground)
        dropBorder.boxType = .custom
        dropBorder.borderColor = .controlAccentColor
        dropBorder.fillColor = .clear
        dropBorder.borderWidth = 3
        dropBorder.cornerRadius = 18
        dropBorder.isHidden = true
        hero.wantsLayer = true
        access.wantsLayer = true
        registerForDraggedTypes([.fileURL])
        for (i, button) in navigation.enumerated() { button.tag = i }
        for (i, button) in navigation.enumerated() { button.shortcut = "⌘" + String(i + 1) }
        direct.shortcut = "⌘J"
        host.shortcut = "⌘B"
        preview.shortcut = "⌘T"
        benchmark.shortcut = "⌘D"
        WorkspaceStyle.help(navigation[0], "输入另一台 Mac 的设备 ID。推荐先仅查看画面，再决定是否请求键鼠。")
        WorkspaceStyle.help(navigation[1], "请求收发一个文件。双方都要允许，传输时不会共享桌面。")
        WorkspaceStyle.help(navigation[2], "查看这台 Mac 保存的设备名称和 ID。收藏不会让对方获得访问权限。")
        WorkspaceStyle.help(direct, "两台 Mac 能通过地址互相访问时，可用 IP 或域名连接，无需配置 ID 服务器。")
        WorkspaceStyle.help(host, "让另一台电脑访问这台 Mac。只需访问别人时，建议保持被控关闭。")
        WorkspaceStyle.help(preview, "用本机生成的测试图查看画面效果，无需录屏权限。")
        WorkspaceStyle.help(benchmark, "用测试图测量本机处理画面的速度，不会连接对方。")
        WorkspaceStyle.help(preferences, "管理服务器、画质和访问权限。修改后点保存才生效。")
        WorkspaceStyle.help(guide, "用几步了解如何连接、配对和共享。可随时跳过或重看。")
        preferences.keyEquivalent = ","
        preferences.keyEquivalentModifierMask = [.command]
        help.setAccessibilityLabel("使用帮助")
        WorkspaceStyle.help(help, "查看按地址和设备 ID 连接两台 Mac 的步骤。")
        rule.boxType = .separator
        bottomRule.boxType = .separator
        for item in [
            brand, linkTitle, localTitle, direct, host, preview, benchmark, guide, preferences, help, rule, bottomRule,
            heading, directory, hero, access, section, search, add, scroll, emptyIcon, emptyTitle, emptyHint,
            clearSearch, offlineHint, localImport, meter,
        ] as [NSView] { addSubview(item) }
        for b in navigation { addSubview(b) }
        addSubview(dropBorder)
        for item in [title, detail, primary, secondary, deviceID, hint, fastPreview] as [NSView] {
            hero.addSubview(item)
        }
        deviceID.font = .monospacedDigitSystemFont(ofSize: 17, weight: .medium)
        deviceID.controlSize = .large
        deviceID.bezelStyle = .roundedBezel
        deviceID.usesSingleLineMode = true
        deviceID.placeholderString = "输入对方的设备 ID"
        deviceID.setAccessibilityLabel("远程设备 ID")
        deviceID.identifier = .init("remote-device-id")
        primary.identifier = .init("connect-or-setup")
        heading.font = WorkspaceStyle.heading
        primary.pointSize = 14
        fastPreview.pointSize = 12
        WorkspaceStyle.help(fastPreview, "用生成的画面试试 1080p 和每秒 60 帧，不录屏、不联网，也不改动设置。")
        WorkspaceStyle.help(deviceID, "填对方给你的设备 ID，再按回车选择验证方式。这里不会自动收藏。")
        WorkspaceStyle.help(add, "把名称和设备 ID 存在这台 Mac。不会发起连接或授予权限。")
        WorkspaceStyle.help(search, "按名称或 ID 筛选收藏。清空搜索即可查看全部设备。")
        WorkspaceStyle.help(clearSearch, "清空搜索条件，重新显示所有收藏。")
        secondary.pointSize = 14
        search.placeholderString = "搜索名称或设备 ID"
        search.setAccessibilityLabel("搜索收藏设备")
        search.identifier = .init("device-search")
        emptyTitle.alignment = .center
        emptyHint.alignment = .center
        emptyIcon.imageScaling = .scaleProportionallyUpOrDown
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
        table.style = .fullWidth
        table.rowHeight = Self.deviceRowHeight
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.backgroundColor = WorkspaceStyle.surface
        table.setAccessibilityLabel("收藏的设备")
        scroll.documentView = table
        directory.toolTip = "查看和更换服务器配置"
        WorkspaceStyle.help(localImport, "把离线时的收藏复制到当前服务器列表，保留原来的收藏，跳过重复设备。")
        emptyIcon.setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let l = rail
        let x = l + margin
        let width = w - x - margin
        brand.frame = NSRect(x: 14, y: 37, width: l - 23, height: 56)
        linkTitle.frame = NSRect(x: 28, y: 108, width: l - 40, height: 18)
        for (i, button) in (navigation + [direct]).enumerated() {
            button.frame = WorkspaceStyle.navigationFrame(top: 132, index: i)
        }
        rule.frame = NSRect(x: 26, y: 294, width: l - 52, height: 1)
        localTitle.frame = NSRect(x: 28, y: 308, width: l - 40, height: 18)
        for (i, button) in [host, preview, benchmark].enumerated() {
            button.frame = WorkspaceStyle.navigationFrame(top: 332, index: i)
        }
        bottomRule.frame = NSRect(x: 26, y: h - 100, width: l - 52, height: 1)
        guide.frame = WorkspaceStyle.navigationFrame(top: h - 90, index: 0)
        preferences.frame = NSRect(x: 16, y: h - 52, width: l - 72, height: 34)
        help.frame = NSRect(x: l - 50, y: h - 52, width: 34, height: 34)
        heading.frame = NSRect(x: x - 2, y: 26, width: width - 300, height: 32)
        let serverWidth = min(280, max(142, directory.intrinsicContentSize.width + 16))
        directory.frame = NSRect(x: w - margin - serverWidth, y: 26, width: serverWidth, height: 32)

        hero.frame = NSRect(x: x, y: 74, width: width, height: 158)
        let content = min(440, width - 182)
        title.frame = NSRect(x: 0, y: 7, width: content, height: 28)
        detail.frame = NSRect(x: 0, y: 41, width: content, height: 22)
        hint.frame = NSRect(x: 0, y: 124, width: content, height: 20)
        fastPreview.frame = NSRect(x: 0, y: 118, width: 172, height: 30)
        if ready {
            let field = min(content - 122, 252)
            deviceID.frame = NSRect(x: 0, y: 74, width: field, height: 34)
            primary.frame = NSRect(x: field + 10, y: 72, width: 110, height: 38)
        } else {
            primary.frame = NSRect(x: 0, y: 72, width: 128, height: 38)
            secondary.frame = NSRect(x: 138, y: 72, width: 128, height: 38)
        }
        access.frame = NSRect(x: x, y: h - 92, width: width, height: 72)
        let y = sectionY
        let trailing: CGFloat = localImport.isHidden ? 0 : 158
        offlineHint.frame = NSRect(x: x - 2, y: 67, width: width - trailing, height: 24)
        localImport.frame = NSRect(x: w - margin - 146, y: 62, width: 146, height: 34)
        section.frame = NSRect(x: x - 2, y: y + 3, width: section.fittingSize.width + 3, height: 25)
        meter.frame = NSRect(x: section.frame.maxX + 6, y: y + 7, width: 96, height: 20)
        add.frame = NSRect(x: w - margin - 106, y: y, width: 106, height: 30)
        search.frame = NSRect(x: add.frame.minX - 218, y: y, width: 206, height: 30)
        let area = listFrame
        listBackground.frame = area
        dropBorder.frame = bounds.insetBy(dx: 2, dy: 2)
        scroll.frame = area.insetBy(dx: 1, dy: 1)
        if let column = table.tableColumns.first { column.width = scroll.contentSize.width }
        let middle = area.midY
        emptyIcon.frame = NSRect(x: area.midX - 22, y: middle - 50, width: 44, height: 36)
        emptyTitle.frame = NSRect(x: x + 8, y: middle - 4, width: width - 16, height: 22)
        emptyHint.frame = NSRect(x: x + 8, y: middle + 23, width: width - 16, height: 21)
        clearSearch.frame = NSRect(x: area.midX - 58, y: middle + 20, width: 116, height: 30)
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
