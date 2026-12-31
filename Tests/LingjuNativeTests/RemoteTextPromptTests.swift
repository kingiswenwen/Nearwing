import AppKit
import Testing
@testable import LingjuNative

@MainActor
struct RemoteTextPromptTests {
    @Test(arguments: [true, false])
    func buttonAndReturnSubmitTheLiveDraftOnce(click: Bool) throws {
        _ = NSApplication.shared
        var results = [String?]()
        let prompt = RemoteTextPrompt(peer: "测试", epoch: 7) { results.append($0) }
        let window = prompt.alert.window
        prompt.alert.layout()
        #expect(window.makeFirstResponder(prompt.field))
        let editor = try #require(prompt.field.currentEditor() as? NSTextView)
        let value = "  中文 👩🏽‍💻 e\u{301}  "
        editor.insertText(value, replacementRange: NSRange(location: NSNotFound, length: 0))
        let send = prompt.alert.buttons[0]
        #expect(prompt.alert.buttons.allSatisfy { $0.toolTip?.isEmpty == false })
        #expect(prompt.field.toolTip?.contains("回车") == true)
        #expect(prompt.hint.stringValue.contains("\(value.utf8.count) / 4096"))
        #expect(send.target === prompt && prompt.field.target === prompt)
        #expect(send.action == prompt.field.action && send.keyEquivalent == "\r")
        if click { send.performClick(nil) }
        else { editor.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        #expect(results.count == 1)
        #expect(results.first.flatMap { $0 }?.utf8.elementsEqual(value.utf8) == true)
        send.performClick(nil)
        prompt.cancel()
        #expect(results.count == 1)
        #expect(prompt.field.stringValue.isEmpty)
    }

    @Test func transientLossKeepsDraftAndStillNeedsAnExplicitSend() {
        _ = NSApplication.shared
        var results = [String?]()
        let prompt = RemoteTextPrompt(peer: "测试", epoch: 11) { results.append($0) }
        let send = prompt.alert.buttons[0]
        prompt.field.stringValue = "画面恢复后继续"
        prompt.ready = false
        #expect(!send.isEnabled && prompt.hint.stringValue.contains("尚未发送"))
        send.performClick(nil)
        _ = prompt.field.sendAction(prompt.field.action, to: prompt.field.target)
        prompt.ready = true
        #expect(results.isEmpty && send.isEnabled)
        send.performClick(nil)
        #expect(results == ["画面恢复后继续"])
    }

    @Test func cancellationDiscardsDraftAndLateSubmit() {
        _ = NSApplication.shared
        var results = [String?]()
        let prompt = RemoteTextPrompt(peer: "测试", epoch: 3) { results.append($0) }
        prompt.field.stringValue = "不应发送"
        prompt.cancel()
        prompt.alert.buttons[0].performClick(nil)
        #expect(results == [nil] && prompt.field.stringValue.isEmpty)
    }

    @Test func unconfirmedCompositionCannotSendThePhoneticDraft() throws {
        _ = NSApplication.shared
        var results = [String?]()
        let prompt = RemoteTextPrompt(peer: "测试", epoch: 3) { results.append($0) }
        prompt.alert.layout()
        #expect(prompt.alert.window.makeFirstResponder(prompt.field))
        let editor = try #require(prompt.field.currentEditor() as? NSTextView)
        let insertion = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: insertion)
        prompt.alert.buttons[0].performClick(nil)
        #expect(results.isEmpty && prompt.hint.stringValue.contains("候选字"))
        editor.insertText("你", replacementRange: insertion)
        prompt.alert.buttons[0].performClick(nil)
        #expect(results == ["你"])
    }

    @Test func invalidDraftIsEditableAndLimitUsesUTF8Bytes() {
        _ = NSApplication.shared
        var results = [String?]()
        let prompt = RemoteTextPrompt(peer: "测试", epoch: 1) { results.append($0) }
        let allowed = String(repeating: "🍵", count: 1024)
        let change = Notification(name: NSControl.textDidChangeNotification, object: prompt.field)
        #expect(!prompt.alert.buttons[0].isEnabled)
        for invalid in ["", "x\0y", allowed + "!"] {
            prompt.field.stringValue = invalid
            prompt.controlTextDidChange(change)
            #expect(!prompt.alert.buttons[0].isEnabled)
            prompt.alert.buttons[0].performClick(nil)
            #expect(results.isEmpty && prompt.field.stringValue == invalid)
        }
        prompt.field.stringValue = allowed
        prompt.controlTextDidChange(change)
        #expect(prompt.alert.buttons[0].isEnabled)
        prompt.alert.buttons[0].performClick(nil)
        #expect(results == [allowed])
    }
}

extension RemoteTextPromptTests {
    @Test func centeredEditorPreservesPastedLineBreaksAndComposedCharacters() throws {
        _ = NSApplication.shared
        var results: [String?] = []
        let prompt = RemoteTextPrompt(peer: "示例", epoch: 8) { results.append($0) }
        prompt.alert.layout()
        try #require(prompt.alert.window.makeFirstResponder(prompt.field))
        let editor = try #require(prompt.field.currentEditor() as? NSTextView)
        let rect = prompt.field.convert(editor.visibleRect, from: editor)
        #expect(abs(rect.midY - prompt.field.bounds.midY) <= 0.5)
        let text = "第一行\n第二行 👩🏽‍💻 e\u{301}"
        editor.insertText(text, replacementRange: .init(location: NSNotFound, length: 0))
        prompt.alert.buttons[0].performClick(nil)
        #expect(results.count == 1)
        #expect(results.first.flatMap { $0 }?.utf8.elementsEqual(text.utf8) == true)
    }
}
