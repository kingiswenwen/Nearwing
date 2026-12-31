import AppKit
import Testing

@testable import LingjuNative

@MainActor struct BookmarkEditorTests {
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func editorAndRemovalKeepAnAlignedFooterAndWrapLongNames(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let desk = try Device(id: "123456789", alias: String(repeating: "室", count: 60))
        let edit = BookmarkEditorPanel(device: desk, canRemove: true)
        let remove = BookmarkRemovalPanel(device: desk)
        defer { edit.close(); remove.close() }
        for panel in [edit, remove] as [NSPanel] {
            panel.appearance = NSAppearance(named: appearance)
            let view = try #require(panel.contentView)
            view.layoutSubtreeIfNeeded()
            #expect(view.frame.width == 444 && view.frame.height < 470)
            let icon = try #require(view.subviews.compactMap { $0 as? DialogIcon }.first)
            #expect(icon.frame.origin == NSPoint(x: 24, y: 24))
            let separator = try #require(view.subviews.compactMap { $0 as? NSBox }.first)
            #expect(separator.boxType == .separator && separator.frame.minX == 24)
            let actions = view.subviews.compactMap { $0 as? NSButton }
            for (i, action) in actions.enumerated() {
                #expect(action.frame.minY > separator.frame.maxY && action.frame.height == 36)
                #expect(view.bounds.insetBy(dx: 24, dy: 20).contains(action.frame))
                #expect(!actions.dropFirst(i + 1).contains { $0.frame.intersects(action.frame) })
            }
        }
        #expect(edit.removeButton.hasDestructiveAction && !edit.removeButton.isBordered)
        #expect(remove.message.frame.height > 40 && remove.message.stringValue.contains(desk.alias))
        #expect(remove.message.frame.maxY < remove.detail.frame.minY)
        #expect(remove.cancelButton.cell === remove.defaultButtonCell && remove.removeButton.keyEquivalent.isEmpty)
    }

    @Test func saveRequiresAValidNameAndIDAndUsesTheLiveFieldEditor() throws {
        _ = NSApplication.shared
        for mode in [NSAppearance.Name.aqua, .darkAqua] {
            let panel = BookmarkEditorPanel(device: nil, canRemove: false)
            defer { panel.close() }
            panel.appearance = NSAppearance(named: mode)
            let view = try #require(panel.contentView)
            view.layoutSubtreeIfNeeded()
            #expect(panel.initialFirstResponder === panel.alias)
            #expect(panel.backgroundColor == WorkspaceStyle.canvas)
            #expect(panel.cancelButton.acceptsFirstMouse(for: nil))
            #expect(panel.accessibilityCancelButton() as? NSButton === panel.cancelButton)
            for item in [panel.alias, panel.deviceID, panel.saveButton, panel.cancelButton, panel.hint] as [NSView] {
                let rect = item.convert(item.bounds, to: view)
                #expect(!rect.isEmpty && view.bounds.insetBy(dx: 16, dy: 16).contains(rect))
            }
            func checkDisabled() {
                #expect(!panel.saveButton.isEnabled && panel.saveButton.bezelColor == nil)
                #expect(panel.saveButton.keyEquivalent.isEmpty && panel.defaultButtonCell == nil)
            }
            checkDisabled()
            let change = Notification(name: NSControl.textDidChangeNotification)
            panel.alias.stringValue = "书房"
            panel.controlTextDidChange(change)
            checkDisabled()
            try #require(panel.makeFirstResponder(panel.deviceID))
            let editor = try #require(panel.deviceID.currentEditor())
            editor.string = "123"
            panel.controlTextDidChange(change)
            checkDisabled()
            editor.string = "123 456 789"
            panel.controlTextDidChange(change)
            #expect(panel.saveButton.isEnabled && panel.saveButton.bezelColor == WorkspaceStyle.accent)
            #expect(panel.defaultButtonCell === panel.saveButton.cell && panel.saveButton.keyEquivalent == "\r")
            #expect(try panel.draft == Device(id: "123456789", alias: "书房"))
            panel.alias.stringValue = "   "
            panel.controlTextDidChange(change)
            checkDisabled()
        }
    }

    @Test func disabledRemovalExplainsHowToProceedInTheMenuAndEditor() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        let desk = try Device(id: "123456789", alias: "书房")
        let book = DeviceBook(store: store, server: nil)
        try book.add(desk)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        home.window?.contentView?.layoutSubtreeIfNeeded()
        let cell = try #require(ui.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
        try #require(cell.more.accessibilityPerformShowMenu())
        let menu = try #require(ui.deviceMenu)
        let remove = try #require(menu.buttons.last)
        #expect(!remove.isEnabled && remove.toolTip?.contains("主窗口") == true)
        let labels = try #require(menu.panel.contentView?.subviews.compactMap { $0 as? NSTextField })
        #expect(labels.contains { $0.stringValue == remove.toolTip && !$0.isHidden })
        #expect(labels.contains { $0.stringValue == desk.alias })
        #expect(labels.contains { $0.stringValue == Device.prettyID(desk.id) })
        menu.dismiss()

        let panel = BookmarkEditorPanel(device: desk, canRemove: false)
        defer { panel.close() }
        let fields = try #require(panel.contentView?.subviews.compactMap { $0 as? NSTextField })
        #expect(!panel.removeButton.isEnabled)
        #expect(fields.contains { $0.stringValue == panel.removeButton.toolTip && !$0.isHidden })
        #expect(try book.list() == [desk])
    }

    @Test func returnOnlySavesOnExplicitSubmissionAndBothFieldsTargetSave() throws {
        _ = NSApplication.shared
        let editor = BookmarkEditorPanel(device: nil, canRemove: false)
        defer { editor.close() }
        for field in [editor.alias, editor.deviceID] {
            #expect(field.target === editor && field.action == editor.saveButton.action)
            #expect(field.cell?.sendsActionOnEndEditing == false)
        }
        #expect(editor.cancelButton.keyEquivalent == "\u{1b}")
        #expect(editor.initialFirstResponder === editor.alias)
        #expect(editor.cancelButton.action == #selector(NSResponder.cancelOperation(_:)))
        #expect(!editor.saveButton.isEnabled)
    }
}
