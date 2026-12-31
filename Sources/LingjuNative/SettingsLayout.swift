import AppKit

/// Use AppKit's sidebar and unified title bar as a single window surface.
/// The sidebar and the form both keep their content below the title bar.
@MainActor final class SettingsSidebar: SettingsColumn {
    private let brand = BrandHeader()
    private let connection = WorkspaceStyle.text("远程连接", 11, .semibold, .secondaryLabelColor)
    private let preferences = WorkspaceStyle.text("使用偏好", 11, .semibold, .secondaryLabelColor)
    private let badge = WorkspaceStyle.text("仅保存在本机", 12, .medium, .secondaryLabelColor)
    let buttons = SettingsPane.allCases.map { pane in
        let (title, symbol, description) = pane.info
        let button = WorkspaceButton(title, symbol: symbol, kind: .navigation)
        button.tag = pane.rawValue
        WorkspaceStyle.help(button, "打开「" + title + "」。" + description)
        return button
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        [brand, connection, preferences, badge].forEach(addSubview)
        buttons.forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = bounds.width
        brand.frame = NSRect(x: 13, y: safeAreaInsets.top, width: width - 26, height: 56)
        var y = brand.frame.maxY + 14
        let split = SettingsPane.display.rawValue
        for (heading, rows) in [(connection, buttons[..<split]), (preferences, buttons[split...])] {
            heading.frame = NSRect(x: 24, y: y, width: width - 42, height: 17)
            y += 20
            for button in rows {
                button.frame = NSRect(x: 10, y: y, width: width - 20, height: WorkspaceStyle.navigationHeight)
                y += 37
            }
            y += 14
        }
        badge.frame = NSRect(x: 24, y: bounds.height - 41, width: width - 42, height: 20)
    }
}

extension SettingsWindowController: NSToolbarDelegate {
    private static let file = NSToolbarItem.Identifier("Nearwing.settings.file")
    private static let paste = NSToolbarItem.Identifier("Nearwing.settings.paste")
    private static let smooth = NSToolbarItem.Identifier("Nearwing.settings.smooth")

    func install(_ sidebar: SettingsSidebar, in window: NSWindow) -> NSView {
        let frame = NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size)
        let split = NSSplitViewController()
        split.splitView.isVertical = true
        split.splitView.frame = frame
        let navigation = NSViewController()
        navigation.view = sidebar
        let rail = NSSplitViewItem(sidebarWithViewController: navigation)
        rail.minimumThickness = WorkspaceStyle.rail
        rail.maximumThickness = 236
        rail.preferredThicknessFraction = WorkspaceStyle.rail / frame.width
        rail.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        let content = NSViewController()
        content.view = NSView(frame: frame)
        let detail = NSSplitViewItem(viewController: content)
        detail.minimumThickness = 544
        split.addSplitViewItem(rail)
        split.addSplitViewItem(detail)
        window.contentViewController = split
        let toolbar = NSToolbar(identifier: "Nearwing.Settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbarStyle = .unified
        window.toolbar = toolbar
        window.setContentSize(frame.size)
        window.contentView?.layoutSubtreeIfNeeded()
        return content.view
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [Self.file, Self.paste, Self.smooth]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let command: (title: String, symbol: String, action: Selector, help: String)
        switch id {
        case Self.file:
            command = ("导入文件…", "square.and.arrow.down", #selector(importServer),
                       "选取可信的 .lingju 或 JSON 文件，只填入服务器信息。核对后点「保存设置」才会生效。")
        case Self.paste:
            command = ("粘贴配置码", "doc.on.clipboard", #selector(pasteServer),
                       "读取剪贴板中的配置码。先比较两台电脑的服务器信息，再决定是否填入草稿。")
        case Self.smooth:
            command = ("推荐 60 帧设置", "wand.and.stars", #selector(prepare60FPS),
                       "想让滚动更顺畅时试用。改为每秒最多 60 帧、自动编码和码率，开启低延迟与平滑显示，关闭 4:4:4。保存后用于新连接。")
        default:
            return nil
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = command.title
        item.title = command.title
        item.image = NSImage(systemSymbolName: command.symbol, accessibilityDescription: nil)
        item.target = self
        item.action = command.action
        item.toolTip = command.help
        item.isBordered = true
        return item
    }

    func updateToolbar(for pane: SettingsPane) {
        window?.title = pane.info.0
        window?.setAccessibilityTitle(Identity.name + " 设置 · " + pane.info.0)
        guard let toolbar = window?.toolbar else { return }
        let commands: [NSToolbarItem.Identifier] = switch pane {
        case .server: [Self.file, Self.paste]
        case .display: [Self.smooth]
        default: []
        }
        let fixed = toolbarDefaultItemIdentifiers(toolbar).count
        guard toolbar.items.dropFirst(fixed).map(\.itemIdentifier) != commands else { return }
        while toolbar.items.count > fixed { toolbar.removeItem(at: fixed) }
        for id in commands { toolbar.insertItem(withItemIdentifier: id, at: toolbar.items.count) }
    }
}
