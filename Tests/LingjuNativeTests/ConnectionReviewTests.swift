import AppKit
import Testing
@testable import LingjuNative

@MainActor
struct ConnectionReviewTests {
    @Test func longNamesKeepTheTargetOptionsAndWarningsVisible() throws {
        _ = NSApplication.shared
        let server = ServerProfile(idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        var settings = try ClientSettings.defaults()
        settings.server = server
        settings.access = ClientSettings.Access.Preset.full.access

        func labels(_ view: NSView) -> [String] {
            guard !view.isHidden else { return [] }
            if let field = view as? NSTextField { return [field.stringValue] }
            return view.subviews.flatMap(labels)
        }

        for name in [String(repeating: "书房", count: 30), String(repeating: "💻", count: 60)] {
            let device = try Device(id: "Nearwing_Demo_01", alias: name)
            let desktop = WorkspaceStyle.alert("desktopcomputer")
            let access = AuthenticationPrompt.reviewDesktop(
                to: desktop, device: device, server: server, saved: true,
                access: settings.access, pairedDevice: nil, pairingLocked: true)
            HomeWindowController.addDesktopActions(to: desktop, allowControl: true)
            let files = WorkspaceStyle.alert("folder")
            let transfer = try FileAccessChoice(to: files, device: device, saved: false, settings: settings, secrets: MemorySecrets())
            files.addButton(withTitle: "请求传输")
            files.addButton(withTitle: "取消")
            defer { desktop.window.close(); files.window.close() }
            for (panel, method) in [(desktop, access.method), (files, transfer.method)] {
                panel.layout()
                let form = try #require(panel.accessoryView)
                #expect(panel.messageText.contains(name))
                #expect(method.isDescendant(of: form) && method.window === panel.window)
                #expect(panel.window.frame.width <= 444 && panel.window.frame.height <= 484)
                let displayed = labels(form)
                #expect(displayed.contains(device.id) && displayed.contains(server.comparisonCode))
                #expect(!displayed.contains { $0.contains(server.idServer) || $0.contains(server.publicKey) })
                for button in panel.buttons {
                    #expect(!button.frame.intersects(form.frame))
                    #expect(panel.window.contentView?.bounds.contains(button.frame) == true)
                }
            }
            let hints = try labels(#require(desktop.accessoryView)).joined()
            #expect(hints.contains("解锁钥匙串") && hints.contains("请勿复制密码"))
            #expect(access.clipboard.window === desktop.window && access.audio.window === desktop.window)
        }
    }

    @Test func secureEditorEnablesVerificationOnlyForValidInput() throws {
        _ = NSApplication.shared
        for second in [false, true] {
            let (alert, field) = AuthenticationPrompt.verification(
                second: second, alias: "示例设备", id: "123456789", direct: false)
            defer { alert.window.close() }
            alert.layout()
            let verify = try #require(alert.buttons.first)
            #expect(field.cell is NSSecureTextFieldCell && alert.window.initialFirstResponder === field)
            #expect(!verify.isEnabled && verify.bezelColor == nil)
            try #require(alert.window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            let cases = second
                ? [("123", false), ("012345", true), ("12345a", false), ("１２３４５６", false), ("", false)]
                : [("离线示例", true), (String(repeating: "界", count: 342), false), ("", false)]
            for (text, valid) in cases {
                editor.insertText(text, replacementRange: .init(location: 0, length: editor.string.utf16.count))
                #expect(verify.isEnabled == valid)
                #expect(verify.bezelColor == (valid ? WorkspaceStyle.accent : nil))
            }
        }
    }
}
