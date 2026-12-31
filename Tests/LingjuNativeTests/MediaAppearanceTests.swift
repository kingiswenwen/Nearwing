import AppKit
import Testing
@testable import LingjuNative

@MainActor
struct MediaAppearanceTests {
    private func action(_ title: String, in root: NSView) throws -> WorkspaceButton {
        let stacks = root.subviews.compactMap { $0 as? NSStackView }
        let controls = (root.subviews + stacks.flatMap(\.arrangedSubviews)).compactMap { $0 as? WorkspaceButton }
        return try #require(controls.first { $0.title == title })
    }

    @Test func onlyDisconnectingAnApprovedSessionUsesTheDestructiveStyle() throws {
        _ = NSApplication.shared
        let viewer = SessionWindowController(session: try NativeSession())
        defer { viewer.close() }
        viewer.onConnectionAction = { _ in Issue.record("Unexpected reconnect") }
        let window = try #require(viewer.window)
        let root = try #require(window.contentView)
        window.setFrame(.init(origin: .zero, size: window.minSize), display: false)
        try viewer.update(.waiting)
        let end = try action("取消", in: root)
        #expect(!end.hasDestructiveAction && end.bezelColor == nil)
        try viewer.update(.approved(direct: true))
        try viewer.update(.capabilities(.init(epoch: 1, keyboard: false, clipboard: false, current: 31,
                                             screens: [.init(index: 31, width: 32768, height: 32768)])))
        root.layoutSubtreeIfNeeded()
        let bar = try #require(root.subviews.compactMap { $0 as? NSStackView }.first)
        let displays = try #require(bar.arrangedSubviews.compactMap { $0 as? NSPopUpButton }.first)
        #expect(displays.bounds.width >= displays.intrinsicContentSize.width)
        #expect(displays.bounds.width <= max(182, displays.intrinsicContentSize.width) + 1)
        #expect(end.title == "断开" && end.hasDestructiveAction && end.bezelColor == WorkspaceStyle.danger)
        #expect(end.sendAction(end.action, to: end.target))
        #expect(end.title == "关闭" && end.accessibilityLabel() == end.title)
        #expect(!end.hasDestructiveAction && end.bezelColor == nil)
        let problem = try #require(root.subviews.compactMap { $0 as? ConnectionProblem }.first)
        #expect(problem.actionButton.bezelColor == WorkspaceStyle.accent)
        #expect(problem.actionButton.keyEquivalent.isEmpty)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func fileSelectionMovesThePrimaryActionWithoutGrantingTransferAccess(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let files = TransferWindowController(alias: "示例")
        defer { files.close() }
        let window = try #require(files.window)
        window.appearance = NSAppearance(named: appearance)
        window.setContentSize(window.contentMinSize)
        let root = try #require(window.contentView)
        let list = #"{"state":"list","epoch":1,"directory":"/","atRoot":true,"entries":[{"name":"项目","directory":true,"size":0},{"name":"示例.txt","directory":false,"size":128}]}"#
        try files.update(.files(TransferNotice.parse(Data(list.utf8))))
        root.layoutSubtreeIfNeeded()
        let scroll = try #require(root.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try #require(scroll.documentView as? NSTableView)
        let upload = try action("上传文件…", in: root)
        let download = try action("下载文件…", in: root)
        #expect(upload.kind == .primary && download.kind == .secondary)
        for (index, title) in ["打开文件夹", "下载文件…"].enumerated() {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            root.layoutSubtreeIfNeeded()
            let row = try #require(table.rowView(atRow: index, makeIfNecessary: true) as? WorkspaceSelectionRow)
            #expect(row.interiorBackgroundStyle == .emphasized)
            for column in 0..<table.numberOfColumns {
                let cell = try #require(table.view(atColumn: column, row: index, makeIfNecessary: true) as? NSTableCellView)
                #expect(cell.textField?.textColor == WorkspaceStyle.selectedText)
                if column == 0 { #expect(cell.imageView?.symbolConfiguration != nil) }
            }
            #expect(upload.kind == .secondary && download.kind == .primary)
            #expect(download.title == title && download.accessibilityLabel() == title)
            for button in [upload, download] {
                #expect(!button.isEnabled && button.bezelColor == nil)
                #expect(button.imageHugsTitle && button.bounds.width >= button.intrinsicContentSize.width)
                #expect(button.alignmentRect(forFrame: button.frame).height == WorkspaceStyle.actionHeight)
            }
        }
        table.deselectAll(nil)
        #expect(upload.kind == .primary && download.kind == .secondary)
        let size = try #require(table.view(atColumn: 1, row: 1, makeIfNecessary: true) as? NSTableCellView)
        #expect(size.textField?.textColor == .secondaryLabelColor)
        let close = try action("断开", in: root)
        #expect(close.hasDestructiveAction && close.bezelColor == WorkspaceStyle.danger)
        files.stop()
        #expect(close.title == "关闭" && !close.hasDestructiveAction && close.bezelColor == nil)
    }

    @Test func localActionsResetTintAndLabelsWhenCancelledBeforeTheFirstFrame() throws {
        _ = NSApplication.shared
        let preview = PreviewWindowController(settings: try .defaults())
        let local = LocalCheckWindowController {
            AppMemory(main: .inactive, viewer: .inactive, host: .inactive, transfer: .inactive)
        }
        defer { preview.close(); local.close() }
        let root = try #require(preview.window?.contentView)
        let board = try action("测试图", in: root)
        let halt = try action("停止", in: root)
        #expect(board.bezelColor == WorkspaceStyle.accent && !halt.isEnabled && halt.bezelColor == nil)
        preview.startBoard()
        #expect(!board.isEnabled && board.bezelColor == nil)
        #expect(halt.isEnabled && halt.bezelColor == WorkspaceStyle.danger)
        preview.stop()
        #expect(board.isEnabled && board.bezelColor == WorkspaceStyle.accent && halt.bezelColor == nil)

        let localRoot = try #require(local.window?.contentView)
        let start = try action("开始测评", in: localRoot)
        #expect(start.bezelColor == WorkspaceStyle.accent)
        local.beginBenchmark()
        #expect(start.title == "取消" && start.bezelColor == nil)
        #expect(start.sendAction(start.action, to: start.target))
        #expect(!local.testing && start.accessibilityLabel() == "开始测评")
        #expect(start.bezelColor == WorkspaceStyle.accent)
    }

    @Test func diagnosticButtonsEmphasizeOnlyAvailableActions() throws {
        _ = NSApplication.shared
        let network = NetworkCheckPanel()
        let diagnostics = ConnectionPanel()
        defer { network.close(); diagnostics.close() }
        network.start(configured: false) { Issue.record("Unexpected network access"); return "" }
        let offline = try #require(network.window?.contentView)
        let retry = try action("重新检查", in: offline)
        #expect(!retry.isEnabled && retry.bezelColor == nil && retry.keyEquivalent == "\r")
        let panel = try #require(diagnostics.window?.contentView)
        let copy = try action("复制诊断摘要", in: panel)
        #expect(!copy.isEnabled && copy.bezelColor == nil)
        diagnostics.render(SessionMetrics(start: 0).snapshot(at: 1), ended: true)
        #expect(copy.isEnabled && copy.bezelColor == WorkspaceStyle.accent)
        #expect(copy.imageHugsTitle && copy.keyEquivalent.isEmpty)
    }
}
