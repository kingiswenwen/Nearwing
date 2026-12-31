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
        copy.frame = NSRect(x: detail.frame.maxX + 3, y: 35, width: 30, height: 26)
    }
    override func draw(_ dirtyRect: NSRect) {
        WorkspaceStyle.box(bounds.insetBy(dx: 0.5, dy: 0.5), WorkspaceStyle.cardRadius, WorkspaceStyle.surface, stroke: WorkspaceStyle.edge)
        WorkspaceStyle.box(
            NSRect(x: 13, y: 16, width: 40, height: 40), 11, WorkspaceStyle.accent.withAlphaComponent(0.09))
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: state.frame.minX - 11, y: 20, width: 7, height: 7)).fill()
    }
}

@MainActor final class ConnectionBar: NSView {
    override var isFlipped: Bool { true }
    var files = false
}

/// Explain the selected row using the same observations as its status columns.
/// The device list gets priority whenever the window cannot accommodate both.
@MainActor final class DeviceNotes: NSView {
    override var isFlipped: Bool { true }
    private let divider = NSBox()
    private let titles = (0..<2).map { _ in WorkspaceStyle.text("", 13, .medium) }
    private let descriptions = (0..<2).map { _ in NSTextField(wrappingLabelWithString: "") }
    private let symbols = ["antenna.radiowaves.left.and.right", "checkmark.shield"].map { name in
        let view = NSImageView()
        view.image = WorkspaceStyle.icon(name, WorkspaceStyle.actionText)
        view.setAccessibilityElement(false)
        return view
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        divider.boxType = .separator
        addSubview(divider)
        for index in titles.indices {
            descriptions[index].font = .systemFont(ofSize: 12)
            descriptions[index].textColor = .secondaryLabelColor
            addSubview(titles[index])
            addSubview(descriptions[index])
            addSubview(symbols[index])
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ device: Device?, presence: DevicePresence?, pairing: PairStatus?, hasServer: Bool) {
        titles[0].stringValue = "在线状态" + (presence.map { " · " + $0.label } ?? "")
        titles[1].stringValue = "设备配对" + (pairing.map { " · " + $0.label } ?? "")
        descriptions[0].stringValue = hasServer
            ? presence?.help ?? "连接后更新在线状态。邻翼不会在后台探测收藏设备。"
            : "先设置服务器，再从「我的设备」导入离线收藏。"
        descriptions[1].stringValue = hasServer
            ? pairing?.help ?? "从「管理」中配对设备。仅收藏名称和 ID 不会授予访问权限。"
            : "收藏只保存在本机。配对时仍需对方确认。"
        for (index, title) in titles.enumerated() {
            title.setAccessibilityLabel([device?.alias, title.stringValue, descriptions[index].stringValue]
                .compactMap { $0 }.joined(separator: "，"))
        }
    }

    override func layout() {
        super.layout()
        divider.frame = NSRect(x: 14, y: 0, width: bounds.width - 28, height: 1)
        let narrow = bounds.width < 500
        let step = min(narrow ? 82 : 70, floor(bounds.height / 2))
        let start = floor((bounds.height - 2 * step) / 2)
        let inset: CGFloat = narrow ? 41 : 50
        let width = bounds.width - inset - 10
        for index in titles.indices {
            let y = start + CGFloat(index) * step + floor((step - (narrow ? 56 : 40)) / 2)
            symbols[index].frame = NSRect(x: inset - 30, y: y, width: 22, height: 20)
            titles[index].frame = NSRect(x: inset, y: y, width: width, height: 20)
            descriptions[index].frame = NSRect(x: inset, y: y + 21, width: width, height: narrow ? 34 : 19)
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
    let permissions = WorkspaceButton("", symbol: "hand.raised", kind: .plain)
    let incoming = WorkspaceButton("来访文件请求", symbol: "tray.and.arrow.down", kind: .secondary)
    let transferLabel = WorkspaceStyle.text("对方发起的请求", 15, .semibold)
    let transferHint = WorkspaceStyle.text("在这台 Mac 上选择发送、接收或拒绝。", 12, .regular, .secondaryLabelColor)
    private let fileRule = NSBox()
    let fileSteps = [
        WorkspaceStyle.text("对方先确认收发方向", 13, .medium),
        WorkspaceStyle.text("发送方选文件，接收方选保存位置。", 12, .regular, .secondaryLabelColor),
    ]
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
    private let rule = NSBox()
    var showBook = false
    var ready = false
    var onConfigDrop: ((URL) -> Void)?
    private var dropActive = false { didSet { dropBorder.isHidden = !dropActive } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        listBackground.titlePosition = .noTitle
        addSubview(listBackground)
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
        rule.boxType = .separator
        fileRule.boxType = .separator
        addSubview(fileRule)
        fileSteps.forEach(addSubview)
        for item in [
            hero, access, section, search, add, header, scroll, notes, emptyIcon, emptyTitle, emptyHint, rule, warning,
            clearSearch, offlineHint, localImport, meter, incoming, transferLabel, transferHint,
        ] as [NSView] { addSubview(item) }
        addSubview(dropBorder)
        for item in [title, detail, primary, secondary, deviceID, hint, fastPreview, direct, permissions] as [NSView] {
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
        WorkspaceStyle.help(permissions, "查看或调整向对方请求的权限。修改预设后需保存。")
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
        let w = bounds.width
        let h = bounds.height
        let x: CGFloat = w < 645 ? 18 : 24
        let files = hero.files
        let total = max(0, w - 2 * x)
        let width = files ? floor((total - 40) * 0.49) : total
        let end = x + width
        let safeTop = safeAreaInsets.top
        let top = safeTop + (h < 550 ? 12 : 16) + (warning.isHidden ? 0 : 24)
        let spacing: CGFloat = h < 550 ? 14 : 18
        let bottom = h - spacing
        warning.frame = NSRect(x: x, y: safeTop + 9, width: total, height: 20)
        access.frame = NSRect(x: x, y: bottom - 72, width: total, height: 72)
        let foot = access.frame.minY - spacing
        let side = end + 40
        let right = max(0, total - width - 40)
        fileRule.isHidden = !files
        if files {
            hero.frame = NSRect(x: side, y: top, width: right, height: 142)
            layoutRequest(right)
            rule.frame = NSRect(x: end + 20, y: top, width: 1, height: foot - top)
            let steps = top + 148 + min(28, max(0, floor((foot - top - 312) / 3)))
            fileSteps[0].frame = NSRect(x: side, y: steps, width: right, height: 20)
            fileSteps[1].frame = NSRect(x: side, y: steps + 23, width: right, height: 19)
            let receive = min(foot - 95, steps + 115)
            fileRule.frame = NSRect(x: side, y: floor((steps + 42 + receive) / 2), width: right, height: 1)
            transferLabel.frame = NSRect(x: side, y: receive, width: right, height: 22)
            transferHint.frame = NSRect(x: side, y: receive + 25, width: right, height: 20)
            incoming.frame = NSRect(x: side, y: receive + 54, width: right, height: WorkspaceStyle.actionHeight)
        } else {
            hero.frame = NSRect(x: x, y: top, width: width, height: ready ? 84 : 104)
            layoutConnection(width)
            rule.frame = NSRect(x: x, y: hero.frame.maxY + 8, width: width, height: 1)
        }
        let sectionTop = showBook || files ? top : hero.frame.maxY + 20
        rule.isHidden = showBook
        section.frame = NSRect(x: x, y: sectionTop + 4, width: section.fittingSize.width + 4, height: 23)
        meter.frame = NSRect(x: section.frame.maxX + 6, y: sectionTop + 7, width: 44, height: 18)
        add.frame = NSRect(x: end - 108, y: sectionTop, width: 108, height: 30)
        let fieldWidth = min(218, max(120, add.frame.minX - meter.frame.maxX - 20))
        search.frame = files
            ? NSRect(x: x, y: sectionTop + 39, width: width, height: 30)
            : NSRect(x: add.frame.minX - fieldWidth - 10, y: sectionTop, width: fieldWidth, height: 30)
        let trailing: CGFloat = localImport.isHidden ? 0 : 154
        offlineHint.frame = NSRect(x: x, y: sectionTop + 41, width: width - trailing, height: 20)
        localImport.frame = NSRect(x: end - 150, y: sectionTop + 34, width: 150, height: 32)
        let y = sectionTop + (showBook || (files && !search.isHidden) ? 77 : 41)
        let available = max(0, foot - y)
        let inset: CGFloat = files ? 2 : 30
        let count = min(CGFloat(table.numberOfRows), floor((available - inset) / table.rowHeight))
        let height = scroll.isHidden ? available : max(0, count) * table.rowHeight + inset
        notes.isHidden = scroll.isHidden || available - height < (files ? 132 : 104)
        notes.frame = NSRect(x: x, y: y + height, width: width, height: max(0, available - height))
        listBackground.frame = NSRect(x: x, y: y, width: width, height: notes.isHidden ? height : available)
        dropBorder.frame = bounds.insetBy(dx: 2, dy: 2)
        scroll.frame = NSRect(x: x + 1, y: y + inset - 1, width: width - 2, height: max(0, height - inset))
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
        title.stringValue = invalid ? "请输入 6–16 位数字或自定义 ID" : (hero.files ? "发起请求" : "快速连接")
        title.textColor = invalid ? WorkspaceStyle.caution : .labelColor
    }

    func showIncoming(_ access: LocalAccess) {
        WorkspaceStyle.apply(access.hasIncomingFile ? .primary : .secondary, to: incoming)
        if !access.hasIncomingFile {
            incoming.bezelColor = WorkspaceStyle.accent
            if #available(macOS 26, *) { incoming.tintProminence = .secondary }
        }
        if access.hasIncomingFile {
            transferLabel.stringValue = access.awaiting ? "有新的文件请求" : "正在收发文件"
            transferHint.stringValue = "回到文件窗口，查看或处理对方的请求。"
            incoming.rename("查看来访请求")
        } else {
            transferLabel.stringValue = "接收对方的请求"
            transferHint.stringValue = "在被控设置允许单文件传输，每次确认。"
            incoming.rename("设置文件接收")
        }
        WorkspaceStyle.help(incoming, access.hasIncomingFile
            ? "回到对方发来的文件请求。" : "打开本机被控设置。只传文件时可以选「仅收发文件」。")
    }

    private func layoutRequest(_ width: CGFloat) {
        title.frame = NSRect(x: 0, y: 4, width: width, height: 24)
        hint.frame = NSRect(x: 0, y: 33, width: width, height: 20)
        hint.alignment = .left
        deviceID.frame = NSRect(x: 0, y: 58, width: width, height: 32)
        detail.frame = NSRect(x: 0, y: 60, width: width, height: 22)
        let actionWidth = ready ? width : floor((width - 8) / 2)
        primary.frame = NSRect(x: 0, y: 97, width: actionWidth, height: WorkspaceStyle.actionHeight)
        secondary.frame = NSRect(x: width - actionWidth, y: 97, width: actionWidth, height: WorkspaceStyle.actionHeight)
    }

    private func layoutConnection(_ width: CGFloat) {
        title.frame = NSRect(x: 0, y: 1, width: width - 248, height: 24)
        detail.frame = NSRect(x: 0, y: 30, width: width, height: 20)
        permissions.frame = NSRect(x: width - 148, y: 0, width: 148, height: 29)
        hint.frame = NSRect(x: width - 242, y: 0, width: 242, height: 22)
        hint.alignment = .right
        fastPreview.frame = NSRect(x: width - 186, y: 65, width: 186, height: 30)
        if ready {
            let end = width - 148
            deviceID.frame = NSRect(x: 0, y: 36, width: end - 124, height: 38)
            primary.frame = NSRect(x: end - 114, y: 35, width: 114, height: WorkspaceStyle.actionHeight)
            direct.frame = NSRect(x: width - 136, y: 35, width: 136, height: WorkspaceStyle.actionHeight)
        } else {
            primary.frame = NSRect(x: 0, y: 60, width: 134, height: WorkspaceStyle.actionHeight)
            secondary.frame = NSRect(x: 144, y: 60, width: 130, height: WorkspaceStyle.actionHeight)
        }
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
