import AppKit

/// AppKit owns the sidebar material, window controls, title and toolbar.
@MainActor final class WorkspaceSplit: NSSplitViewController, NSToolbarDelegate {
    private static let address = NSToolbarItem.Identifier("Nearwing.address")
    private static let permissions = NSToolbarItem.Identifier("Nearwing.permissions")
    private static let preferences = NSToolbarItem.Identifier("Nearwing.settings")
    private static let help = NSToolbarItem.Identifier("Nearwing.help")
    private weak var home: HomeWindowController?

    func install(_ workspace: WorkspaceView, in window: NSWindow, home: HomeWindowController) {
        self.home = home
        let sidebar = NSViewController()
        sidebar.view = workspace.sidebar
        let content = NSViewController()
        content.view = workspace
        let rail = NSSplitViewItem(sidebarWithViewController: sidebar)
        rail.minimumThickness = WorkspaceStyle.rail
        rail.maximumThickness = 236
        rail.preferredThicknessFraction = WorkspaceStyle.rail / WorkspaceView.initialSize.width
        rail.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        let detail = NSSplitViewItem(viewController: content)
        detail.minimumThickness = 586
        splitView.isVertical = true
        splitView.frame = NSRect(origin: .zero, size: WorkspaceView.initialSize)
        addSplitViewItem(rail)
        addSplitViewItem(detail)
        window.contentViewController = self
        let toolbar = NSToolbar(identifier: "Nearwing.Workspace")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbarStyle = .unified
        window.toolbar = toolbar
        window.setContentSize(WorkspaceView.initialSize)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [Self.address, Self.permissions, Self.help, Self.preferences]
    }

    func updateToolbar(in window: NSWindow, mode: WorkspaceIntent, preset: String) {
        guard let toolbar = window.toolbar else { return }
        // Keep help and settings anchored. Only the first command changes
        // when the connection bar already presents the permissions action.
        let commands: [NSToolbarItem.Identifier] = [
            mode == .permissions || mode == .network ? Self.address : Self.permissions,
            Self.help, Self.preferences,
        ]
        let fixed = toolbarDefaultItemIdentifiers(toolbar).count
        if toolbar.items.dropFirst(fixed).map(\.itemIdentifier) != commands {
            while toolbar.items.count > fixed { toolbar.removeItem(at: fixed) }
            for id in commands { toolbar.insertItem(withItemIdentifier: id, at: toolbar.items.count) }
        }
        if let item = toolbar.items.first(where: { $0.itemIdentifier == Self.permissions }) {
            item.title = "权限 · " + preset
            item.label = item.title
            item.toolTip = "访问权限，当前为" + preset + "。更改后保存才生效。"
        }
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let command: (title: String, symbol: String, action: Selector, help: String)
        switch id {
        case Self.address: command = ("按地址连接", "link", #selector(HomeWindowController.showDirect), "按地址连接  ⌘J")
        case Self.permissions: command = ("访问权限", "hand.raised", #selector(HomeWindowController.showPermissions), "设置向对方请求的权限")
        case Self.preferences: command = ("设置", "gearshape", #selector(HomeWindowController.openSettings), "设置  ⌘,")
        case Self.help: command = ("帮助", "questionmark.circle", #selector(HomeWindowController.showHelp), "查看两台 Mac 的连接步骤")
        default: return nil
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = command.title
        item.title = command.title
        item.toolTip = command.help
        item.image = NSImage(systemSymbolName: command.symbol, accessibilityDescription: nil)
        item.isBordered = true
        item.target = home
        item.action = command.action
        return item
    }
}

@MainActor final class WorkspaceSidebar: NSView {
    override var isFlipped: Bool { true }
    private let brand = BrandHeader()
    private let areas = ["远程访问", "这台 Mac", "工具"].map { WorkspaceStyle.text($0, 11, .semibold, .secondaryLabelColor) }
    private let line = NSBox()
    let navigation = WorkspacePage.allCases.map { WorkspaceButton($0.title, symbol: $0.symbol, kind: .navigation) }
    let host = WorkspaceButton("被控设置", symbol: "lock.shield", kind: .navigation)
    let preview = WorkspaceButton("画面预览", symbol: "macwindow", kind: .navigation)
    let benchmark = WorkspaceButton("性能测评", symbol: "waveform.path.ecg", kind: .navigation)
    let guide = WorkspaceButton("新手引导", symbol: "book", kind: .navigation)
    let preferences = WorkspaceButton("设置", symbol: "gearshape", kind: .navigation)
    let help = WorkspaceButton("", symbol: "questionmark.circle", kind: .quiet)

    override init(frame: NSRect) {
        super.init(frame: frame)
        line.boxType = .separator
        addSubview(brand)
        addSubview(line)
        areas.forEach(addSubview)
        for (index, button) in navigation.enumerated() {
            button.tag = index
            button.shortcut = "⌘" + String(index + 1)
            addSubview(button)
        }
        for b in [host, preview, benchmark, guide, preferences, help] { addSubview(b) }
        host.shortcut = "⌘B"
        preview.shortcut = "⌘T"
        benchmark.shortcut = "⌘D"
        WorkspaceStyle.help(navigation[0], "输入另一台 Mac 的设备 ID，或从收藏发起桌面连接。")
        WorkspaceStyle.help(navigation[1], "请求收发一个文件。双方都要允许，传输时不会共享桌面。")
        WorkspaceStyle.help(navigation[2], "管理这台 Mac 保存的设备和配对。收藏不会授予访问权。")
        WorkspaceStyle.help(host, "决定谁可以访问这台 Mac、能看哪个屏幕。")
        WorkspaceStyle.help(preview, "用本机生成的测试图查看画面效果，无需录屏权限。")
        WorkspaceStyle.help(benchmark, "用测试图测量本机处理画面的速度。")
        WorkspaceStyle.help(preferences, "管理服务器、画质和访问权限。保存后生效。")
        WorkspaceStyle.help(guide, "分三步了解如何连接两台 Mac。")
        help.setAccessibilityLabel("使用帮助")
        WorkspaceStyle.help(help, "对照两台 Mac 的操作步骤，按设备 ID 或地址连接，也可以配对常用设备。")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        WorkspaceStyle.layoutSidebar(in: self, brand: brand, groups: [
            (areas[0], navigation), (areas[1], [host]), (areas[2], [preview, benchmark])
        ])
        line.frame = NSRect(x: 19, y: h - 90, width: w - 38, height: 1)
        guide.frame = NSRect(x: 10, y: h - 83, width: w - 20, height: 34)
        preferences.frame = NSRect(x: 10, y: h - 46, width: w - 59, height: 34)
        help.frame = NSRect(x: w - 45, y: h - 46, width: 34, height: 34)
    }
}
