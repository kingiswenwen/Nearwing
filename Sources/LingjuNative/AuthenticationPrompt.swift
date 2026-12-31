import AppKit

enum CredentialFrame {
    // 4-byte big-endian length, one type byte, then UTF-8. Keep this out of
    // preferences, the launch environment, diagnostics and queued commands.
    static func withBytes(_ value: String, second: Bool, write: (Data) throws -> Void) throws {
        let bytes = value.utf8
        guard (1...1024).contains(bytes.count), !bytes.contains(0),
            !second || (bytes.count == 6 && bytes.allSatisfy({ (48...57).contains($0) }))
        else { throw ViewerError.invalidCredential }
        var frame = Data(capacity: bytes.count + 5)
        var size = UInt32(bytes.count + 1).bigEndian
        defer { frame.resetBytes(in: 0..<frame.count) }
        withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
        frame.append(second ? 1 : 0)
        frame.append(contentsOf: bytes)
        try write(frame)
    }
}

@MainActor
final class DesktopAccessChoice: NSView {
    let method: NSPopUpButton
    let audio = NSButton(checkboxWithTitle: "本次请求系统声音（不含麦克风）", target: nil, action: nil)
    let clipboard = NSPopUpButton()
    private let access: ClientSettings.Access
    private let pairedDevice: Device?
    private var lastMethod: Int?
    var requestsAudio: Bool {
        access.audio && method.indexOfSelectedItem == lastMethod && !audio.isHidden && audio.isEnabled && audio.state == .on
    }

    init(method: NSPopUpButton, access: ClientSettings.Access, pairedDevice: Device?) {
        self.method = method
        self.access = access
        self.pairedDevice = pairedDevice
        let soundHeight: CGFloat = access.audio ? 36 : 0
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: soundHeight + 76))
        method.frame = NSRect(x: 0, y: soundHeight + 44, width: 320, height: 32)
        method.target = self
        method.action = #selector(syncChoice)
        addSubview(method)
        clipboard.frame = NSRect(x: 0, y: soundHeight + 4, width: 320, height: 32)
        clipboard.autoenablesItems = false
        clipboard.setAccessibilityLabel("本次剪贴板方式")
        clipboard.addItems(withTitles: ["剪贴板 · 关闭", "剪贴板 · 手动收发文本", "剪贴板 · 双向自动同步文本"])
        clipboard.item(at: 2)?.isEnabled = access.syncsText
        AuthenticationPrompt.explainClipboard(clipboard)
        addSubview(clipboard)
        audio.frame = NSRect(x: 5, y: 2, width: 310, height: 26)
        audio.isHidden = !access.audio
        audio.state = .off
        addSubview(audio)
        syncChoice()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    @objc func syncChoice() {
        let selection = method.indexOfSelectedItem
        let valid = (0...1).contains(selection) || (selection == 2 && pairedDevice != nil)
        let paired = valid && selection == 2
        clipboard.isEnabled = access.exchangesText && valid
        audio.isEnabled = valid && access.audio
        // A fresh paired form mirrors the saved shortcut, never the previous
        // session. Switching away discards one-off changes in both directions.
        if !clipboard.isEnabled || selection != lastMethod {
            clipboard.selectItem(at: paired && clipboard.isEnabled ? (access.syncsText ? 2 : 1) : 0)
        }
        if !audio.isEnabled || selection != lastMethod {
            audio.state = paired && access.playsPairedAudio ? .on : .off
        }
        lastMethod = selection
        let permission = selection != 0 ? "对方须提前允许声音，自动重连时不会继续请求。"
            : "对方要单独同意，双方都能随时停止。"
        WorkspaceStyle.help(audio, "勾选后请求对方 Mac 的系统声音，不采集麦克风。" + permission)
    }

    func request(_ device: Device, settings: ClientSettings, control: Bool) throws -> ViewerRequest {
        let index = method.indexOfSelectedItem
        guard index == lastMethod, (0...2).contains(index),
              settings.access == access else { throw SettingsIssue.changedOnDisk }
        if index == 2 && device != pairedDevice { throw DeviceIssue.stale }
        let selection = clipboard.isEnabled ? clipboard.indexOfSelectedItem : 0
        let sync = selection == 2 && access.syncsText
        // A one-off request never enables the underlying system audio,
        // keyboard or clipboard permissions and is never written to disk.
        var session = settings
        if !sync { session.access.autoClipboard = false }
        return try ViewerRequest(device, session, control: control, clipboard: selection == 1 || sync,
                                 usePassword: index != 0, audio: requestsAudio, trusted: index == 2)
    }
}

/// File sessions have a separate local approval and no desktop permissions.
@MainActor
struct FileAccessChoice {
    let method: NSPopUpButton
    private let paired: ViewerRequest?
    private let target: Device
    private let settings: ClientSettings

    init(to alert: NSAlert, device: Device, saved: Bool, settings: ClientSettings,
         secrets: any HostSecrets = HostKeychain()) throws {
        target = device
        self.settings = settings
        var locked = false
        do {
            paired = saved ? try ViewerPair.shortcut(device, settings: settings, files: true, secrets: secrets) : nil
        } catch ViewerError.pairingUnavailable {
            paired = nil
            locked = true
        }
        method = AuthenticationPrompt.attachChoice(to: alert, paired: paired != nil)
        if locked {
            // Do not silently send an attended request when the key is locked.
            method.addItem(withTitle: "配对密钥不可用，请选择验证方式")
            method.lastItem?.toolTip = "先解锁本机钥匙串，或手动选择另一种验证方式。"
            method.selectItem(at: 2)
            alert.informativeText += "\n请解锁钥匙串后重试，或手动选择其他验证方式。"
        }
    }

    func request() throws -> ViewerRequest {
        switch method.indexOfSelectedItem {
        case 0, 1: return try ViewerRequest(target, settings, files: true, usePassword: method.indexOfSelectedItem == 1)
        case 2:
            guard let paired else { throw ViewerError.pairingUnavailable }
            return paired
        default: throw ViewerError.protocolViolation
        }
    }
}

@MainActor
final class AuthenticationPrompt {
    private var alert: NSAlert?
    private var field: NSSecureTextField?
    var active: Bool { alert != nil }

    static func explainClipboard(_ control: NSPopUpButton) {
        WorkspaceStyle.help(control, "双方允许键鼠和剪贴板后，可手动收发纯文本。自动同步会覆盖剪贴板。")
        control.item(at: 0)?.toolTip = "两台 Mac 的剪贴板互不影响。"
        control.item(at: 1)?.toolTip = "需要传文字时自己点发送或取回，只传纯文本。"
        control.item(at: 2)?.toolTip = "双方都开启后，新复制的文字会自动覆盖另一端剪贴板。切换 App 后仍生效，勿复制密码。"
    }

    static func attachChoice(to confirm: NSAlert, paired: Bool = false) -> NSPopUpButton {
        let choice = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 32))
        choice.addItems(withTitles: ["验证方式 · 由对方点接受", "验证方式 · 使用远程访问密码"])
        if paired { choice.addItem(withTitle: "验证方式 · 使用设备配对（免密）") }
        choice.selectItem(at: paired ? 2 : 0)
        choice.setAccessibilityLabel("本次连接的验证方式")
        WorkspaceStyle.help(choice, "选择这次怎么确认身份。对方在电脑前时建议让对方点接受，已配对的 Mac 可以用设备配对。")
        choice.item(at: 0)?.toolTip = "推荐。对方要在电脑前点接受才能连接。"
        choice.item(at: 1)?.toolTip = "连接时输入对方设置的远程访问密码。不要使用 Mac 开机密码。"
        if paired { choice.item(at: 2)?.toolTip = "用已配对的这台 Mac 验证身份，免输访问密码。" }
        confirm.accessoryView = choice
        return choice
    }

    static func attachDesktopChoice(to confirm: NSAlert, access: ClientSettings.Access,
                                    pairedDevice: Device? = nil) -> DesktopAccessChoice {
        let method = attachChoice(to: confirm, paired: pairedDevice != nil)
        confirm.accessoryView = nil
        let group = DesktopAccessChoice(method: method, access: access, pairedDevice: pairedDevice)
        confirm.accessoryView = group
        return group
    }

    static func credentialField(second: Bool) -> NSSecureTextField {
        let field = NSSecureTextField()
        field.controlSize = .large
        field.frame.size = NSSize(width: 320, height: field.intrinsicContentSize.height)
        field.placeholderString = second ? "六位数字验证码" : "远程访问密码"
        field.setAccessibilityLabel(second ? "验证码" : "远程访问密码")
        return field
    }

    // Keep the event reader running while a sheet is visible. A timeout or
    // disconnect must immediately dismiss the prompt and discard its contents.
    func present(
        second: Bool, owner: NSWindow, alias: String, process: ViewerProcess,
        onFailure: @escaping @MainActor (Error) -> Void
    ) throws {
        guard !active, second || process.usePassword, owner.attachedSheet == nil else {
            throw ViewerError.protocolViolation
        }
        let alert = NSAlert()
        let field = Self.credentialField(second: second)
        alert.messageText = second ? "输入“\(alias)”的验证码" : "验证“\(alias)”的远程访问密码"
        let hint =
            second
            ? "请输入身份验证器生成的六位数字。不会将本机设为受信任设备。"
            : (process.peerFamily != nil
                ? "直连主机校验通过。请输入对方为本次直连设置的独立密码，切勿填写 Mac 开机密码。"
                : "请输入对方 RustDesk 的远程访问密码。请勿填写 Mac 开机密码。")
        alert.informativeText = "设备 ID：\(process.deviceID) · 已加密\n\n" + hint + " 仅本次使用，不保存。"
        WorkspaceStyle.help(field, hint + "仅用于这次连接，不会保存。")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        WorkspaceStyle.help(alert.addButton(withTitle: "验证"), "提交本次输入，验证通过后继续连接。")
        WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "放弃这次连接，并清空已输入的内容。")
        self.alert = alert
        self.field = field
        alert.beginSheetModal(for: owner) { [weak self, weak alert, weak process] response in
            guard let self, let alert, self.alert === alert, let process, let field = self.field else { return }
            self.alert = nil
            self.field = nil
            defer { field.stringValue = "" }
            guard response == .alertFirstButtonReturn else {
                onFailure(ViewerError.cancelled)
                return
            }
            do { try process.answer(field.stringValue, second: second) } catch { onFailure(error) }
        }
    }

    func dismiss() {
        let pending = alert
        alert = nil
        field?.stringValue = ""
        field = nil
        if let sheet = pending?.window, let owner = sheet.sheetParent {
            owner.endSheet(sheet, returnCode: .abort)
        }
    }
}
