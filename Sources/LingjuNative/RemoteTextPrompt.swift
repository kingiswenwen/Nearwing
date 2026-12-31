import AppKit

/// Read the live editor on a click and the committed field on Return. Both
/// paths consume the same completion before AppKit ends the editing session.
@MainActor
final class RemoteTextPrompt: NSObject, NSTextFieldDelegate {
    let epoch: UInt64
    let alert = WorkspaceStyle.alert("textformat")
    let field = CenteredTextField(frame: NSRect(x: 0, y: 30, width: 396, height: 34))
    let hint = NSTextField(labelWithString: "")
    private var completion: ((String?) -> Void)?
    var ready = true {
        didSet { if ready != oldValue { updateHint() } }
    }

    init(peer: String, epoch: UInt64, completion: @escaping (String?) -> Void) {
        self.epoch = epoch
        self.completion = completion
        super.init()
        alert.messageText = "输入到“\(peer)”"
        alert.informativeText = "文字将输入到对方光标处。请先确认文稿和光标位置。发送后键鼠仍会暂停。"
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 396, height: 68))
        field.placeholderString = "输入要发送的文字"
        field.setAccessibilityLabel("要输入到远端的文字")
        WorkspaceStyle.help(field, "输入要发给对方的文字。按回车发送一次，请避免输入密码等敏感内容。")
        field.cell?.sendsActionOnEndEditing = false
        field.delegate = self
        field.target = self
        field.action = #selector(submit)
        form.addSubview(field)
        hint.frame = NSRect(x: 2, y: 2, width: 392, height: 20)
        hint.font = .systemFont(ofSize: 12)
        form.addSubview(hint)
        alert.accessoryView = form
        let send = alert.addButton(withTitle: "发送")
        WorkspaceStyle.help(send, "将本框文字提交一次。请在远端文稿里核对结果，键鼠保持暂停。")
        send.setAccessibilityIdentifier("session-submit-text")
        send.target = self
        send.action = #selector(submit)
        send.keyEquivalent = "\r"
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1b}"
        WorkspaceStyle.help(cancel, "丢弃这段文字并关闭输入框，不发送到远端。")
        alert.window.initialFirstResponder = field
        updateHint()
    }

    func present(on owner: NSWindow) {
        alert.beginSheetModal(for: owner) { [weak self] _ in self?.cancel() }
    }

    func controlTextDidBeginEditing(_ obj: Notification) { updateHint() }
    func controlTextDidChange(_ obj: Notification) { updateHint() }

    private func updateHint() {
        let editor = field.currentEditor() as? NSTextView
        let composing = editor?.hasMarkedText() == true
        let draft = editor?.string ?? field.stringValue
        let count = draft.utf8.count
        let valid = (1...4096).contains(count) && !draft.contains("\0")
        alert.buttons[0].isEnabled = completion != nil && ready && valid && !composing
        hint.textColor = .secondaryLabelColor
        if !ready {
            hint.stringValue = "正在等待画面恢复，文字尚未发送。恢复后请再点发送。"
        } else if composing || draft.isEmpty {
            hint.stringValue = "使用输入法时，先选好候选字，再按回车发送。"
        } else if count > 4096 || draft.contains("\0") {
            hint.textColor = WorkspaceStyle.caution
            hint.stringValue = count > 4096 ? "文字超过 4096 字节，请分段发送。" : "请输入有效文字。"
        } else {
            hint.stringValue = "按回车发送　·　\(count) / 4096 字节"
        }
    }

    @objc private func submit() {
        guard ready, completion != nil else { return }
        let editor = field.currentEditor() as? NSTextView
        let value = editor?.string ?? field.stringValue
        hint.textColor = WorkspaceStyle.caution
        if editor?.hasMarkedText() == true {
            hint.stringValue = "请先确认输入法候选字，再发送。"
        } else if value.isEmpty || value.contains("\0") {
            hint.stringValue = "请输入有效文字。"
        } else if value.utf8.count > 4096 {
            hint.stringValue = "文字超过 4096 字节，请分段发送。"
        } else {
            finish(value)
        }
    }

    func cancel() { finish(nil) }

    private func finish(_ value: String?) {
        guard let completion else { return }
        self.completion = nil
        field.stringValue = ""
        alert.buttons[0].isEnabled = false
        if let owner = alert.window.sheetParent {
            owner.endSheet(alert.window, returnCode: value == nil ? .cancel : .OK)
        }
        completion(value)
    }
}
