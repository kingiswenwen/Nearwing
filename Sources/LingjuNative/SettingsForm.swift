import AppKit

@MainActor class SettingsColumn: NSView {
    override var isFlipped: Bool { true }
}

/// Each form owns its disclosure state. Collapsing the last group changes
/// the scroll range but keeps its fields (including unsaved edits) alive.
@MainActor final class SettingsForm: SettingsColumn {
    typealias Section = (String, String, [SettingsRow])

    private let disclosure = NSButton()
    private let advancedGroup: NSView

    init(_ sections: [Section], advanced: (String, [SettingsRow]), header: NSView? = nil, actions: [NSButton] = []) {
        advancedGroup = Self.group(advanced.1)
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 0))
        autoresizingMask = [.width]
        var top: CGFloat = 0
        func append(_ view: NSView, height: CGFloat, spacing: CGFloat) {
            view.frame = NSRect(x: 24, y: top, width: bounds.width - 48, height: height)
            view.autoresizingMask = [.width]
            addSubview(view)
            top += height + spacing
        }
        if let header { append(header, height: header.frame.height, spacing: 14) }
        for (name, symbol, rows) in sections {
            let icon = NSImageView(frame: NSRect(x: 24, y: top, width: 18, height: 19))
            icon.image = WorkspaceStyle.icon(symbol, WorkspaceStyle.accent, size: 14)
            icon.setAccessibilityElement(false)
            addSubview(icon)
            let heading = WorkspaceStyle.text(name, 13, .semibold)
            heading.frame = NSRect(x: 48, y: top, width: bounds.width - 72, height: 20)
            heading.autoresizingMask = [.width]
            addSubview(heading)
            top += 26
            let group = Self.group(rows)
            append(group, height: group.frame.height, spacing: 16)
        }
        disclosure.title = "高级选项 · " + advanced.0
        disclosure.identifier = .init("settings-advanced")
        disclosure.setAccessibilityLabel(disclosure.title)
        disclosure.alignment = .left
        disclosure.font = .systemFont(ofSize: 13, weight: .medium)
        disclosure.isBordered = false
        disclosure.contentTintColor = .linkColor
        disclosure.imagePosition = .imageLeading
        disclosure.target = self
        disclosure.action = #selector(toggleAdvanced)
        append(disclosure, height: 26, spacing: 8)
        // Keep the server actions fully visible beside the disclosure even
        // with persistent scroll bars and the smallest window.
        var trailing = disclosure.frame.maxX
        for button in actions.reversed() {
            let size = button.intrinsicContentSize
            button.frame = NSRect(x: trailing - size.width, y: disclosure.frame.midY - size.height / 2,
                                  width: size.width, height: size.height)
            button.autoresizingMask = [.minXMargin]
            trailing = button.frame.minX - (button.hasDestructiveAction ? 16 : 8)
        }
        actions.forEach(addSubview)
        disclosure.frame.size.width = trailing - disclosure.frame.minX
        append(advancedGroup, height: advancedGroup.frame.height, spacing: 12)
        setAdvanced(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private static func group(_ rows: [SettingsRow]) -> NSView {
        let rowHeight: CGFloat = 42
        let group = SettingsColumn(frame: NSRect(x: 0, y: 0, width: 652, height: rowHeight * CGFloat(rows.count)))
        let background = WorkspaceStyle.card()
        background.frame = group.bounds
        background.autoresizingMask = [.width, .height]
        group.addSubview(background)
        for (index, row) in rows.enumerated() {
            let top = rowHeight * CGFloat(index)
            if index > 0 {
                let line = NSBox(frame: NSRect(x: 16, y: top, width: group.bounds.width - 32, height: 1))
                line.boxType = .separator
                line.autoresizingMask = [.width]
                group.addSubview(line)
            }
            row.frame = NSRect(x: 0, y: top, width: group.bounds.width, height: rowHeight)
            row.autoresizingMask = [.width]
            group.addSubview(row)
        }
        return group
    }

    @objc private func toggleAdvanced() {
        window?.makeFirstResponder(disclosure)
        setAdvanced(advancedGroup.isHidden)
        if !advancedGroup.isHidden {
            let region = disclosure.frame.union(advancedGroup.frame)
            scrollToVisible(region.insetBy(dx: 0, dy: -10))
        }
    }

    func setAdvanced(_ expanded: Bool) {
        advancedGroup.isHidden = !expanded
        disclosure.image = WorkspaceStyle.icon(expanded ? "chevron.down" : "chevron.right", .linkColor, size: 11)
        disclosure.setAccessibilityExpanded(expanded)
        WorkspaceStyle.help(disclosure, (expanded ? "收起" : "展开") + disclosure.title + "。保留当前草稿。")
        let end = expanded ? advancedGroup.frame.maxY : disclosure.frame.maxY
        frame.size.height = end + 12
        window?.recalculateKeyViewLoop()
    }
}

/// All editable fields start at the same column. Only switches and actions
/// align to the trailing edge. Notes are short, optional, single-line cues.
@MainActor final class SettingsRow: SettingsColumn {
    private let title: NSTextField
    private let note: NSTextField?
    private let control: NSControl

    init(_ name: String, _ item: NSControl, _ help: String, _ cue: String? = nil) {
        title = WorkspaceStyle.text(name, 13, .medium)
        note = cue.map { WorkspaceStyle.text($0, 12, .regular, .secondaryLabelColor) }
        control = item
        super.init(frame: .zero)
        if !(item is NSButton) || item is NSPopUpButton { item.setAccessibilityLabel(name) }
        for view in [title, note, control].compactMap({ $0 }) {
            WorkspaceStyle.help(view, help)
            addSubview(view)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let left: CGFloat = 16
        let start = left + 134
        let right = bounds.width - left
        func aligned(_ item: NSControl, _ x: CGFloat, _ width: CGFloat, height: CGFloat? = nil) -> NSRect {
            var frame = NSRect(x: x, y: 0, width: width, height: height ?? item.intrinsicContentSize.height)
            frame.origin.y = bounds.midY - item.alignmentRect(forFrame: frame).midY
            return frame
        }
        title.frame = aligned(title, left, start - left - 8)
        switch control {
        case is NSSwitch:
            let width = control.intrinsicContentSize.width
            control.frame = aligned(control, right - width, width)
            if let note { note.frame = aligned(note, start, control.frame.minX - start - 16) }
        case is NSPopUpButton:
            control.frame = aligned(control, start, 220)
        case is NSButton:
            control.frame = aligned(control, right - 158, 158)
        case let field as NSTextField where field.alignment == .right:
            field.frame = aligned(field, start, 100)
            if let note { note.frame = aligned(note, start + 112, right - start - 112) }
        case let field as NSTextField where field.lineBreakMode == .byCharWrapping:
            // Keep a narrow fingerprint in two equal halves. Wrapping the
            // field itself keeps all 64 characters intact for copying.
            let available = right - start
            var width = available
            if field.stringValue.count == 64, let font = field.font {
                let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
                if 64 * digit + 6 > available { width = ceil(32 * digit) + 6 }
            }
            let area = aligned(field, start, width, height: 40)
            let height = ceil(field.cell?.cellSize(forBounds: area).height ?? 20)
            field.frame = aligned(field, start, area.width, height: min(40, height))
        default:
            control.frame = aligned(control, start, right - start)
        }
    }
}

/// The selection is derived from the six switches, even after undo, reload
/// or manual edits. No preset is selected for a custom combination.
@MainActor final class AccessPresetPicker: SettingsColumn {
    let control = NSSegmentedControl(labels: ["仅查看", "日常办公", "完整控制"],
                                     trackingMode: .selectOne, target: nil, action: nil)
    private let summary = WorkspaceStyle.text("", 13)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 652, height: 68))
        control.identifier = .init("access-preset")
        control.setAccessibilityLabel("访问权限预设")
        control.segmentDistribution = .fillEqually
        control.controlSize = .large
        control.segmentStyle = .rounded
        let choices = [
            ("eye", "仅查看画面，不请求键鼠、文本、文件或声音。"),
            ("briefcase", "操作远程桌面，手动收发纯文本，单独传输文件。"),
            ("keyboard", "在日常办公基础上增加双向自动同步文本、系统音频和配对连接请求声音。")
        ]
        for (index, item) in choices.enumerated() {
            control.setImage(NSImage(systemSymbolName: item.0, accessibilityDescription: nil), forSegment: index)
            control.setToolTip(item.1, forSegment: index)
        }
        WorkspaceStyle.help(control, "选择预设后仍可单独调整权限。点「保存设置」才会应用到新连接。")
        control.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 36)
        summary.frame = NSRect(x: 0, y: 44, width: bounds.width, height: 22)
        for view in [control, summary] {
            view.autoresizingMask = [.width]
            addSubview(view)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ access: ClientSettings.Access) {
        let preset = access.preset
        control.selectedSegment = preset?.rawValue ?? -1
        summary.textColor = access.syncsText ? WorkspaceStyle.caution : .secondaryLabelColor
        switch preset {
        case .viewOnly:
            summary.stringValue = "只看画面。需要编辑文档和收发文件时，选择「日常办公」。"
        case .office:
            summary.stringValue = "可用键鼠、手动收发纯文本，或单独传输文件。"
        case .full:
            summary.stringValue = "配对快连会请求声音和双向文本同步。新文本会覆盖剪贴板，勿复制密码。"
        case nil:
            var items = [String]()
            if access.syncsText { items.append("新文本会覆盖剪贴板，勿复制密码") }
            if access.playsPairedAudio { items.append("配对快连请求声音") }
            if access.clipboard && !access.input { items.append("收发文本需开启键盘与鼠标") }
            summary.stringValue = "自定义 · " + (items.isEmpty ? "按下方开关请求权限" : items.joined(separator: "，"))
        }
    }
}
