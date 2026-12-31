import AppKit

enum CredentialFrame {
    static func isValid(_ value: String, second: Bool) -> Bool {
        let bytes = value.utf8
        return (1...1024).contains(bytes.count) && !bytes.contains(0)
            && (!second || (bytes.count == 6 && bytes.allSatisfy({ (48...57).contains($0) })))
    }

    // 4-byte big-endian length, one type byte, then UTF-8. Keep this out of
    // preferences, the launch environment, diagnostics and queued commands.
    static func withBytes(_ value: String, second: Bool, write: (Data) throws -> Void) throws {
        guard isValid(value, second: second) else { throw ViewerError.invalidCredential }
        let bytes = value.utf8
        var frame = Data(capacity: bytes.count + 5)
        var size = UInt32(bytes.count + 1).bigEndian
        defer { frame.resetBytes(in: 0..<frame.count) }
        withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
        frame.append(second ? 1 : 0)
        frame.append(contentsOf: bytes)
        try write(frame)
    }
}

/// Keep password entry under AppKit's secure editor. No observer stores the
/// draft and the same validation applies to a button click and Return.
@MainActor
final class CredentialField: NSSecureTextField {
    private let second: Bool
    weak var submitButton: NSButton? { didSet { refresh() } }

    init(second: Bool) {
        self.second = second
        super.init(frame: .zero)
        controlSize = .large
        frame.size = NSSize(width: ConnectionReview.width, height: intrinsicContentSize.height)
        placeholderString = second ? "六位数字验证码" : "远程访问密码"
        setAccessibilityLabel(second ? "验证码" : "远程访问密码")
        cell?.sendsActionOnEndEditing = false
        target = self
        action = #selector(submit)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        refresh()
    }

    private func refresh() {
        let editor = currentEditor() as? NSTextView
        submitButton?.isEnabled = editor?.hasMarkedText() != true
            && CredentialFrame.isValid(editor?.string ?? stringValue, second: second)
    }

    @objc private func submit() {
        refresh()
        guard let submitButton, submitButton.isEnabled else { return }
        submitButton.performClick(nil)
    }
}

/// Both request sheets identify the same destination. Keep the identifiers
/// together, separate from the options for this one request.
@MainActor
private final class ConnectionReview: NSView {
    static let width: CGFloat = 396
    override var isFlipped: Bool { true }

    init(device: Device, comparisonCode: String, options: NSView, notice: String, warning: String = "") {
        let width = Self.width
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        let identity = WorkspaceStyle.card()
        identity.frame = NSRect(x: 0, y: 0, width: width, height: 54)
        addSubview(identity)
        let divider = NSBox()
        divider.boxType = .separator
        divider.frame = NSRect(x: width / 2, y: 9, width: 1, height: 36)
        addSubview(divider)
        let identifiers = [("设备 ID", Device.prettyID(device.id)), ("配置核对码", comparisonCode)]
        for (index, item) in identifiers.enumerated() {
            let x = width / 2 * CGFloat(index) + 14
            let label = WorkspaceStyle.text(item.0, 12, .medium, .secondaryLabelColor)
            let value = WorkspaceStyle.text(item.1, 14, .medium)
            value.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
            value.setAccessibilityLabel(item.0)
            label.frame = NSRect(x: x, y: 7, width: width / 2 - 28, height: 17)
            value.frame = NSRect(x: x, y: 27, width: width / 2 - 28, height: 20)
            addSubview(label)
            addSubview(value)
        }
        options.setFrameOrigin(NSPoint(x: 0, y: identity.frame.maxY + 12))
        addSubview(options)
        var y = options.frame.maxY + 8
        for (text, color) in [(notice, NSColor.secondaryLabelColor), (warning, WorkspaceStyle.caution)] where !text.isEmpty {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 12)
            label.textColor = color
            label.preferredMaxLayoutWidth = width - 4
            label.frame = NSRect(x: 0, y: y, width: width, height: ceil(label.fittingSize.height))
            addSubview(label)
            y = label.frame.maxY + 5
        }
        setFrameSize(NSSize(width: width, height: y - 5))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    static func row(_ title: String, _ popup: NSPopUpButton, at y: CGFloat, in form: NSView) {
        let label = WorkspaceStyle.text(title, 13, .medium)
        label.frame = NSRect(x: 0, y: y + 6, width: 83, height: 20)
        WorkspaceStyle.help(label, popup.toolTip ?? title)
        popup.frame = NSRect(x: 90, y: y, width: width - 90, height: 32)
        form.addSubview(label)
        form.addSubview(popup)
    }
}

@MainActor
final class DesktopAccessChoice: NSView {
    let method: NSPopUpButton
    let audio = WorkspaceCheckbox(checkboxWithTitle: "本次请求系统声音（不含麦克风）", target: nil, action: nil)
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
        let soundHeight: CGFloat = access.audio ? 31 : 0
        super.init(frame: NSRect(x: 0, y: 0, width: ConnectionReview.width, height: soundHeight + 68))
        method.target = self
        method.action = #selector(syncChoice)
        ConnectionReview.row("验证方式", method, at: soundHeight + 36, in: self)
        clipboard.autoenablesItems = false
        clipboard.setAccessibilityLabel("本次剪贴板方式")
        clipboard.addItems(withTitles: ["关闭", "手动收发文本", "双向自动同步文本"])
        clipboard.item(at: 2)?.isEnabled = access.syncsText
        AuthenticationPrompt.explainClipboard(clipboard)
        ConnectionReview.row("剪贴板", clipboard, at: soundHeight, in: self)
        audio.frame = NSRect(x: 94, y: 2, width: bounds.width - 94, height: 26)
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

    init(to alert: WorkspaceAlert, device: Device, saved: Bool, settings: ClientSettings,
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
        method = AuthenticationPrompt.attachChoice(paired: paired != nil)
        if locked {
            // Do not silently send an attended request when the key is locked.
            method.addItem(withTitle: "配对密钥不可用，请选择验证方式")
            method.lastItem?.toolTip = "先解锁本机钥匙串，或手动选择另一种验证方式。"
            method.selectItem(at: 2)
        }
        alert.messageText = "向“\(device.alias)”请求文件传输？"
        alert.informativeText = "每次只收发一个文件，不共享目录。"
        let options = NSView(frame: NSRect(x: 0, y: 0, width: ConnectionReview.width, height: 32))
        ConnectionReview.row("验证方式", method, at: 0, in: options)
        alert.accessoryView = ConnectionReview(
            device: device, comparisonCode: settings.server?.comparisonCode ?? "—", options: options,
            notice: "对方需在「被控设置」开启单文件传输，再选择发送或接收。",
            warning: locked ? AuthenticationPrompt.pairingWarning : "")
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
    private var alert: WorkspaceAlert?
    private var field: NSSecureTextField?
    var active: Bool { alert != nil }

    static func explainClipboard(_ control: NSPopUpButton) {
        WorkspaceStyle.help(control, "双方允许键鼠和剪贴板后，可手动收发纯文本。自动同步会覆盖剪贴板。")
        control.item(at: 0)?.toolTip = "两台 Mac 的剪贴板互不影响。"
        control.item(at: 1)?.toolTip = "需要传文字时自己点发送或取回，只传纯文本。"
        control.item(at: 2)?.toolTip = "双方都开启后，新复制的文字会自动覆盖另一端剪贴板。切换 App 后仍生效，勿复制密码。"
    }

    static func attachChoice(to confirm: WorkspaceAlert? = nil, paired: Bool = false) -> NSPopUpButton {
        let choice = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 32))
        choice.addItems(withTitles: ["由对方确认", "远程访问密码"])
        if paired { choice.addItem(withTitle: "设备配对（免密）") }
        choice.selectItem(at: paired ? 2 : 0)
        choice.setAccessibilityLabel("本次连接的验证方式")
        WorkspaceStyle.help(choice, "选择这次怎么确认身份。对方在电脑前时建议让对方点接受，已配对的 Mac 可以用设备配对。")
        choice.item(at: 0)?.toolTip = "推荐。对方要在电脑前点接受才能连接。"
        choice.item(at: 1)?.toolTip = "连接时输入对方设置的远程访问密码。不要使用 Mac 开机密码。"
        if paired { choice.item(at: 2)?.toolTip = "用已配对的这台 Mac 验证身份，免输访问密码。" }
        confirm?.accessoryView = choice
        return choice
    }

    static func attachDesktopChoice(to confirm: WorkspaceAlert? = nil, access: ClientSettings.Access,
                                    pairedDevice: Device? = nil) -> DesktopAccessChoice {
        let method = attachChoice(paired: pairedDevice != nil)
        let group = DesktopAccessChoice(method: method, access: access, pairedDevice: pairedDevice)
        confirm?.accessoryView = group
        return group
    }

    fileprivate static let pairingWarning = "本机配对密钥不可用。请解锁钥匙串后重试，或选择其他验证方式。"

    static func reviewDesktop(to confirm: WorkspaceAlert, device: Device, server: ServerProfile, saved: Bool,
                              access: ClientSettings.Access, pairedDevice: Device?, pairingLocked: Bool) -> DesktopAccessChoice {
        confirm.messageText = "连接“\(device.alias)”？"
        confirm.informativeText = access.input
            ? "回车仅查看，⌘回车请求控制。获准后点「启用键鼠」。"
            : "当前仅查看。需要控制时，请在「访问权限」开启键盘与鼠标。"
        let options = attachDesktopChoice(access: access, pairedDevice: pairedDevice)
        var notes = [String]()
        if !saved { notes.append("此次连接不会收藏或自动重连。") }
        if access.syncsText {
            notes.append("剪贴板需请求控制。对方未开启自动同步时改为手动收发。")
        } else if access.exchangesText {
            notes.append("手动收发文本需请求控制。可在「访问权限」开启自动同步。")
        } else {
            notes.append("共享剪贴板需要键鼠权限，请在「访问权限」中一并开启。")
        }
        if !access.audio {
            notes.append("如需声音，请在「访问权限」开启系统音频。")
        } else if pairedDevice != nil {
            notes.append("可单独请求本次声音，需对方在被控设置中允许。")
        }
        var warnings = [String]()
        if pairingLocked { warnings.append(pairingWarning) }
        if access.syncsText { warnings.append("自动同步会覆盖剪贴板，切换 App 后仍会继续，请勿复制密码。") }
        confirm.accessoryView = ConnectionReview(
            device: device, comparisonCode: server.comparisonCode, options: options,
            notice: notes.joined(separator: "\n"), warning: warnings.joined(separator: "\n"))
        return options
    }

    static func credentialField(second: Bool) -> CredentialField { CredentialField(second: second) }

    static func verification(second: Bool, alias: String, id: String, direct: Bool) -> (WorkspaceAlert, NSSecureTextField) {
        let alert = WorkspaceStyle.alert(second ? "number.square" : "lock.shield")
        let field = Self.credentialField(second: second)
        alert.messageText = second ? "输入“\(alias)”的验证码" : "验证“\(alias)”的远程访问密码"
        let hint =
            second
            ? "请输入身份验证器生成的六位数字。不会将本机设为受信任设备。"
            : (direct
                ? "直连主机校验通过。请输入对方为本次直连设置的独立密码，切勿填写 Mac 开机密码。"
                : "请输入对方 RustDesk 的远程访问密码。请勿填写 Mac 开机密码。")
        alert.informativeText = "设备 ID  \(Device.prettyID(id))  ·  已加密  ·  仅本次使用，不保存\n" + hint
        WorkspaceStyle.help(field, hint + "仅用于这次连接，不会保存。")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let verify = alert.addButton(withTitle: "验证")
        WorkspaceStyle.help(verify, "提交本次输入，验证通过后继续连接。")
        field.submitButton = verify
        WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "放弃这次连接，并清空已输入的内容。")
        return (alert, field)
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
        let (alert, field) = Self.verification(second: second, alias: alias, id: process.deviceID, direct: process.peerFamily != nil)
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
            do { try process.answer(field.currentEditor()?.string ?? field.stringValue, second: second) }
            catch { onFailure(error) }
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
