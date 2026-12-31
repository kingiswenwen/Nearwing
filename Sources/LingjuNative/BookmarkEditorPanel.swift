import AppKit

/// Keep one draft across validation errors and a cancelled removal confirmation.
/// This panel returns an intent only. The controller rechecks the saved profile and device.
@MainActor final class BookmarkEditorPanel: NSPanel, NSTextFieldDelegate {
    let alias = CenteredTextField(frame: .zero)
    let deviceID = CenteredTextField(frame: .zero)
    let saveButton = WorkspaceButton("保存", kind: .primary)
    let cancelButton = BookmarkButton(title: "取消", target: nil, action: nil)
    let removeButton = WorkspaceButton("移除收藏…", kind: .danger)
    let hint = WorkspaceStyle.text("", 12)

    init(device: Device?, canRemove: Bool, initialID: String = "", locksID: Bool = false) {
        super.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        title = device == nil ? "添加设备" : "编辑设备"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = WorkspaceStyle.canvas
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        let heading = WorkspaceStyle.text(title, 19, .semibold)
        let description = WorkspaceStyle.text("名称和 ID 只保存在这台 Mac 上。收藏不会授予访问权限。", 13, .regular, .secondaryLabelColor)
        let form = NSStackView(views: [heading, description])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 6
        form.setCustomSpacing(18, after: description)
        form.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 20, right: 24)

        let width: CGFloat = 368
        alias.stringValue = device?.alias ?? ""
        alias.placeholderString = "例如，书房的 Mac"
        deviceID.stringValue = device?.id ?? initialID
        deviceID.placeholderString = "对方分享的设备 ID"
        deviceID.isEditable = !locksID
        WorkspaceStyle.help(alias, "取一个自己认得的名字，最多 60 个字。")
        WorkspaceStyle.help(deviceID, locksID ? "当前会话的设备 ID。" : "填写对方分享的设备 ID。请不要在这里输入密码。")
        for (field, label) in [(alias, "设备名称"), (deviceID, "设备 ID")] {
            field.delegate = self
            field.cell?.sendsActionOnEndEditing = false
            field.target = self
            field.action = #selector(save)
            field.setAccessibilityLabel(label)
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            field.heightAnchor.constraint(equalToConstant: 34).isActive = true
            form.addArrangedSubview(WorkspaceStyle.text(label, 13, .medium))
            form.addArrangedSubview(field)
        }
        form.setCustomSpacing(12, after: alias)
        hint.widthAnchor.constraint(equalToConstant: width).isActive = true
        form.addArrangedSubview(hint)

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
        removeButton.target = self
        removeButton.action = #selector(requestRemoval)
        removeButton.isHidden = device == nil
        removeButton.isEnabled = device != nil && canRemove
        let reason = "如需移除，请回到「我的设备」并选中这台 Mac。"
        WorkspaceStyle.help(removeButton, canRemove ? "确认后只移除这条收藏，保留设备信任。" : reason)
        if device != nil && !canRemove {
            form.addArrangedSubview(WorkspaceStyle.text(reason, 12, .regular, .secondaryLabelColor))
        }
        let actions = NSStackView(views: [removeButton, NSView(), cancelButton, saveButton])
        actions.widthAnchor.constraint(equalToConstant: width).isActive = true
        for button in [cancelButton, saveButton] {
            button.widthAnchor.constraint(equalToConstant: 88).isActive = true
        }
        form.setCustomSpacing(16, after: form.arrangedSubviews.last ?? hint)
        form.addArrangedSubview(actions)
        updateValidation()
        setContentSize(NSSize(width: width + form.edgeInsets.left + form.edgeInsets.right,
                              height: form.fittingSize.height))
        contentView = form
        initialFirstResponder = alias
        recalculateKeyViewLoop()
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
