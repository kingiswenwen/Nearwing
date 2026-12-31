import AppKit

// Only the safe action can accept the click that reactivates a window.
@MainActor final class BookmarkButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !hasDestructiveAction }

    override func accessibilityPerformPress() -> Bool {
        if hasDestructiveAction { return super.accessibilityPerformPress() }
        guard isEnabled, window != nil, !isHiddenOrHasHiddenAncestor else { return false }
        return sendAction(action, to: target)
    }
}

@MainActor final class BookmarkRemovalPanel: NSPanel {
    let cancelButton: NSButton = BookmarkButton(title: "取消", target: nil, action: nil)
    let removeButton: NSButton = BookmarkButton(title: "移除收藏", target: nil, action: nil)
    let message = NSTextField(wrappingLabelWithString: "")
    let detail = NSTextField(wrappingLabelWithString: "")
    private var finished = false

    init(device: Device) {
        super.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        title = "移除收藏"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = WorkspaceStyle.canvas
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        message.stringValue = "移除收藏“\(device.alias)”？"
        let form = BookmarkForm(message, symbol: "star.slash", color: WorkspaceStyle.caution)
        detail.stringValue = "设备 ID  " + Device.prettyID(device.id)
        detail.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        form.append(detail, height: 18, spacing: 14)
        let note = WorkspaceStyle.text("仅从本机移除收藏，配对密钥和对方的信任设置会保留。", 13, .regular, .secondaryLabelColor)
        form.append(note, height: 18, spacing: 6)
        for button in [cancelButton, removeButton] {
            button.controlSize = .large
            button.target = self
        }
        WorkspaceStyle.apply(.secondary, to: cancelButton)
        WorkspaceStyle.apply(.danger, to: removeButton)
        // AppKit accents the default Cancel button. Keep the irreversible
        // choice identifiable without giving it an equally strong fill.
        if #available(macOS 26, *) { removeButton.tintProminence = .secondary }
        WorkspaceStyle.help(cancelButton, "保留这条收藏。按回车或 Esc 也可以取消。")
        WorkspaceStyle.help(removeButton, "从本机收藏中移除这台设备，保留配对。要撤销信任，请在被控端操作。")
        cancelButton.action = #selector(cancelOperation(_:))
        cancelButton.keyEquivalent = "\r"
        initialFirstResponder = cancelButton
        defaultButtonCell = cancelButton.cell as? NSButtonCell
        setAccessibilityCancelButton(cancelButton)
        removeButton.action = #selector(confirmRemoval)

        form.install(in: self, cancel: cancelButton, action: removeButton)
    }

    // The editor resumes its unsaved draft on cancellation. The list uses a sheet.
    func runModal() -> NSApplication.ModalResponse {
        center()
        defer { orderOut(nil) }
        return NSApp.runModal(for: self)
    }

    override func cancelOperation(_ sender: Any?) { finish(.cancel) }

    // With keyboard navigation off, the panel itself can keep focus.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            switch event.keyCode {
            case 36, 76, 53: cancelOperation(nil)
            case 49 where firstResponder !== removeButton: cancelOperation(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc private func confirmRemoval() {
        guard NSApp.isActive, isKeyWindow else { return }
        finish(.alertSecondButtonReturn)
    }

    private func finish(_ response: NSApplication.ModalResponse) {
        guard !finished, sheetParent != nil || NSApp.modalWindow === self else { return }
        finished = true
        if let owner = sheetParent {
            owner.endSheet(self, returnCode: response)
        } else if NSApp.modalWindow === self {
            NSApp.stopModal(withCode: response)
        }
    }
}
