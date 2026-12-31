import AppKit

/// Bookmarks have custom responder rules and share a single header and action layout.
@MainActor final class BookmarkForm: NSView {
    override var isFlipped: Bool { true }
    private let inset: CGFloat = 24
    private let width: CGFloat = 396
    private var y: CGFloat = 24

    init(_ title: NSTextField, symbol: String, color: NSColor = WorkspaceStyle.actionText) {
        super.init(frame: .zero)
        let icon = DialogIcon(symbol: symbol, color: color)
        icon.setFrameOrigin(NSPoint(x: inset, y: y))
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        title.preferredMaxLayoutWidth = width - 52
        let limit = NSRect(x: 0, y: 0, width: width - 52, height: 10_000)
        let height = ceil(title.cell?.cellSize(forBounds: limit).height ?? title.fittingSize.height) + 2
        title.frame = NSRect(x: inset + 52, y: y + max(0, floor((40 - height) / 2)), width: width - 52, height: height)
        addSubview(icon)
        addSubview(title)
        y += max(40, height)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func append(_ view: NSView, height: CGFloat, spacing: CGFloat) {
        y += spacing
        view.frame = NSRect(x: inset, y: y, width: width, height: height)
        addSubview(view)
        y += height
    }

    func install(in panel: NSPanel, cancel: NSButton, action: NSButton, leading: NSButton? = nil) {
        let separator = NSBox()
        separator.boxType = .separator
        append(separator, height: 1, spacing: 20)
        y += 14
        var right = width + inset
        for button in [action, cancel] {
            let size = max(86, ceil(button.intrinsicContentSize.width) + 16)
            button.frame = NSRect(x: right - size, y: y, width: size, height: 36)
            right -= size + 10
        }
        if let leading {
            leading.frame = NSRect(x: inset, y: y, width: ceil(leading.intrinsicContentSize.width) + 12, height: 36)
            addSubview(leading)
        }
        addSubview(cancel)
        addSubview(action)
        panel.setContentSize(NSSize(width: width + inset * 2, height: y + 36 + 20))
        panel.contentView = self
        panel.recalculateKeyViewLoop()
    }
}

/// Keep one draft across validation errors and a cancelled removal confirmation.
/// This panel returns an intent only. The controller rechecks the saved profile and device.
@MainActor final class BookmarkEditorPanel: NSPanel, NSTextFieldDelegate {
    let alias = CenteredTextField(frame: .zero)
    let deviceID = CenteredTextField(frame: .zero)
    let saveButton = WorkspaceButton("保存", kind: .primary)
    let cancelButton = BookmarkButton(title: "取消", target: nil, action: nil)
    let removeButton = WorkspaceButton("移除收藏…", symbol: "star.slash", kind: .link)
    let hint = WorkspaceStyle.text("", 12)

    init(device: Device?, canRemove: Bool, initialID: String = "", locksID: Bool = false) {
        super.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        title = device == nil ? "添加设备" : "编辑设备"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = WorkspaceStyle.canvas
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        let form = BookmarkForm(NSTextField(wrappingLabelWithString: title),
                                symbol: device == nil ? "plus" : "pencil")
        let description = WorkspaceStyle.text("收藏只保存在这台 Mac 上，不会授予访问权限。", 13, .regular, .secondaryLabelColor)
        form.append(description, height: 18, spacing: 14)
        alias.stringValue = device?.alias ?? ""
        alias.placeholderString = "例如，书房的 Mac"
        deviceID.stringValue = device?.id ?? initialID
        deviceID.placeholderString = "对方分享的设备 ID"
        deviceID.isEditable = !locksID
        WorkspaceStyle.help(alias, "取一个自己认得的名字，最多 60 个字。")
        WorkspaceStyle.help(deviceID, locksID ? "当前会话的设备 ID。" : "填写对方分享的设备 ID。请不要在这里输入密码。")
        for (field, label) in [(alias, "设备名称"), (deviceID, locksID ? "设备 ID（只读）" : "设备 ID")] {
            field.delegate = self
            field.cell?.sendsActionOnEndEditing = false
            field.target = self
            field.action = #selector(save)
            field.setAccessibilityLabel(label)
            form.append(WorkspaceStyle.text(label, 13, .medium), height: 18, spacing: field === alias ? 18 : 14)
            form.append(field, height: 34, spacing: 6)
        }
        form.append(hint, height: 17, spacing: 7)
        cancelButton.controlSize = .large
        WorkspaceStyle.apply(.secondary, to: cancelButton)
        WorkspaceStyle.help(cancelButton, "放弃本次编辑。按 Esc 也可以取消。")
        cancelButton.target = self
        cancelButton.action = #selector(cancelOperation(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        setAccessibilityCancelButton(cancelButton)
        saveButton.target = self
        saveButton.action = #selector(save)
        removeButton.controlSize = .large
        removeButton.hasDestructiveAction = true
        removeButton.target = self
        removeButton.action = #selector(requestRemoval)
        removeButton.isHidden = device == nil
        removeButton.isEnabled = device != nil && canRemove
        if removeButton.isEnabled {
            removeButton.contentTintColor = WorkspaceStyle.danger
        }
        let reason = "如需移除，请回到「我的设备」并选中这台 Mac。"
        WorkspaceStyle.help(removeButton, canRemove ? "确认后只移除这条收藏，保留设备信任。" : reason)
        if device != nil && !canRemove {
            form.append(WorkspaceStyle.text(reason, 12, .regular, .secondaryLabelColor), height: 17, spacing: 4)
        }
        updateValidation()
        form.install(in: self, cancel: cancelButton, action: saveButton, leading: removeButton)
        initialFirstResponder = alias
    }

    var draft: Device {
        get throws {
            try Device(id: deviceID.currentEditor()?.string ?? deviceID.stringValue,
                       alias: alias.currentEditor()?.string ?? alias.stringValue)
        }
    }

    func controlTextDidChange(_ obj: Notification) { updateValidation() }

    private func updateValidation() {
        let ready = (try? draft) != nil
        saveButton.isEnabled = ready
        saveButton.keyEquivalent = ready ? "\r" : ""
        defaultButtonCell = ready ? saveButton.cell as? NSButtonCell : nil
        let name = alias.currentEditor()?.string ?? alias.stringValue
        let id = deviceID.currentEditor()?.string ?? deviceID.stringValue
        if ready {
            hint.stringValue = "按回车保存收藏，按 Esc 取消。"
        } else if name.count > 60 || name.rangeOfCharacter(from: .controlCharacters) != nil {
            hint.stringValue = "请填写不超过 60 字的设备名称。"
        } else if !id.isEmpty && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hint.stringValue = "请填写设备名称。"
        } else {
            hint.stringValue = "ID 支持 6–16 位数字，或以字母开头的 6–16 位自定义 ID。"
        }
        hint.textColor = .secondaryLabelColor
        WorkspaceStyle.help(saveButton, ready ? "把名称和 ID 保存到本机收藏。" : hint.stringValue)
    }

    func showError(_ error: DeviceIssue) {
        hint.stringValue = error.localizedDescription
        hint.textColor = WorkspaceStyle.caution
    }

    func runModal() -> NSApplication.ModalResponse {
        center()
        defer { orderOut(nil) }
        return NSApp.runModal(for: self)
    }

    override func cancelOperation(_ sender: Any?) {
        if NSApp.modalWindow === self { NSApp.stopModal(withCode: .cancel) }
    }

    @objc private func save() {
        guard NSApp.modalWindow === self, (firstResponder as? NSTextView)?.hasMarkedText() != true,
              saveButton.isEnabled, (try? draft) != nil else { return }
        NSApp.stopModal(withCode: .alertFirstButtonReturn)
    }

    @objc private func requestRemoval() {
        guard NSApp.modalWindow === self, !removeButton.isHidden, removeButton.isEnabled,
              NSApp.isActive, isKeyWindow else { return }
        NSApp.stopModal(withCode: .alertThirdButtonReturn)
    }
}
