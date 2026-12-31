import AppKit

/// The symbol is decorative. The adjacent heading names the action for VoiceOver.
@MainActor final class DialogIcon: NSView {
    private let tint: NSColor
    init(symbol: String, color: NSColor = WorkspaceStyle.actionText, size: CGFloat = 40) {
        tint = color
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        let image = NSImageView(frame: bounds.insetBy(dx: size * 0.21, dy: size * 0.21))
        image.image = WorkspaceStyle.icon(symbol, color, size: size * 0.5)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.autoresizingMask = [.width, .height]
        image.setAccessibilityElement(false)
        setAccessibilityElement(false)
        addSubview(image)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { bounds.size }
    override func draw(_ dirtyRect: NSRect) {
        WorkspaceStyle.box(bounds, bounds.height * 0.28, tint.withAlphaComponent(0.11))
    }
}

extension WorkspaceStyle {
    static func alert(_ symbol: String, warning: Bool = false) -> WorkspaceAlert {
        let prompt = WorkspaceAlert(symbol: symbol)
        if warning { prompt.alertStyle = .warning }
        return prompt
    }
}

@MainActor private final class DialogWindow: NSPanel {
    weak var prompt: WorkspaceAlert?
    override func cancelOperation(_ sender: Any?) { prompt?.cancel() }
}

@MainActor private final class DialogBody: NSView {
    override var isFlipped: Bool { true }
}

/// Native panel shared by synchronous questions and asynchronous sheets.
/// Button results are bound to insertion order, independent of visual order.
@MainActor final class WorkspaceAlert: NSObject {
    let window: NSPanel
    var messageText = ""
    var informativeText = ""
    var alertStyle: NSAlert.Style = .informational
    var accessoryView: NSView? {
        didSet {
            if oldValue !== accessoryView { oldValue?.removeFromSuperview() }
            if let accessoryView { root.addSubview(accessoryView) }
        }
    }
    private(set) var buttons: [NSButton] = []
    private let symbol: String
    private let root = DialogBody()
    private let heading = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let rule = NSBox()
    private var icon: DialogIcon?
    private var scrolling: NSScrollView?
    private var finished = false
    private var requiredFields = [NSTextField]()

    init(symbol: String = "info.circle") {
        self.symbol = symbol
        let panel = DialogWindow(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                                 backing: .buffered, defer: true)
        window = panel
        super.init()
        panel.prompt = self
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = WorkspaceStyle.canvas
        panel.contentView = root
        heading.font = .systemFont(ofSize: 19, weight: .semibold)
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = .secondaryLabelColor
        rule.boxType = .separator
        for view in [heading, detail, rule] { root.addSubview(view) }
    }

    @discardableResult
    func addButton(withTitle title: String) -> NSButton {
        let button = WorkspaceButton(title, kind: buttons.isEmpty ? .primary : .secondary,
                                     target: self, action: #selector(choose(_:)))
        button.tag = buttons.count
        if buttons.isEmpty { button.keyEquivalent = "\r" }
        if title == "取消" && !buttons.isEmpty { button.keyEquivalent = "\u{1b}" }
        buttons.append(button)
        root.addSubview(button)
        return button
    }

    private var cancelButton: NSButton? {
        buttons.first { $0.keyEquivalent == "\u{1b}" } ?? buttons.first { ["取消", "关闭", "完成", "好", "知道了"].contains($0.title) }
    }

    /// Standard text fields consume Return before the panel sees it. Route
    /// only explicit submission to the same action as a click, never Tab.
    func requireInput(_ fields: [NSTextField]) {
        requiredFields = fields
        for field in fields {
            field.cell?.sendsActionOnEndEditing = false
            field.target = self
            field.action = #selector(submitFields)
            NotificationCenter.default.addObserver(self, selector: #selector(refreshFields),
                                                   name: NSControl.textDidChangeNotification, object: field)
        }
        refreshFields()
    }

    private var incomplete: NSTextField? {
        requiredFields.first { ($0.currentEditor()?.string ?? $0.stringValue).isEmpty }
    }

    @objc private func refreshFields() { buttons.first?.isEnabled = incomplete == nil }

    @objc private func submitFields() {
        guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        if let incomplete { window.makeFirstResponder(incomplete) }
        else { buttons.first?.performClick(nil) }
    }

    func layout() {
        if buttons.isEmpty { addButton(withTitle: "好") }
        window.title = messageText
        let margin: CGFloat = 24
        let width = max(396, accessoryView?.frame.width ?? 0)
        let warning = alertStyle != .informational
        icon?.removeFromSuperview()
        let badge = DialogIcon(symbol: symbol, color: warning ? WorkspaceStyle.caution : WorkspaceStyle.actionText)
        icon = badge
        badge.setFrameOrigin(NSPoint(x: margin, y: margin))
        root.addSubview(badge)

        func textHeight(_ field: NSTextField, text: String, width: CGFloat) -> CGFloat {
            field.preferredMaxLayoutWidth = width
            field.stringValue = text
            let bounds = NSRect(x: 0, y: 0, width: width, height: 100_000)
            return ceil(field.cell?.cellSize(forBounds: bounds).height ?? field.fittingSize.height) + 2
        }
        let titleWidth = width - 52
        heading.font = .systemFont(ofSize: 19, weight: .semibold)
        var titleHeight = textHeight(heading, text: messageText, width: titleWidth)
        let compact = titleHeight > 54
        if compact {
            heading.font = .systemFont(ofSize: 16, weight: .semibold)
            titleHeight = textHeight(heading, text: messageText, width: titleWidth)
            badge.setFrameOrigin(NSPoint(x: margin, y: 16))
        }
        let top: CGFloat = compact ? 16 : margin
        heading.frame = NSRect(x: margin + 52, y: top + max(0, floor((40 - titleHeight) / 2)),
                               width: titleWidth, height: titleHeight)
        var y = top + max(40, titleHeight)
        let actionHeight: CGFloat = 36
        let gap: CGFloat = 10
        let cancel = cancelButton
        // A destructive action must never acquire Return simply by being first.
        let primary = buttons[0]
        if primary.hasDestructiveAction && primary.keyEquivalent == "\r" {
            primary.keyEquivalent = ""
            if let cancel { cancel.keyEquivalent = "\r" }
        }
        window.setAccessibilityCancelButton(cancel)
        var widths: [CGFloat] = []
        for button in buttons {
            let style: WorkspaceButton.Style = button.hasDestructiveAction ? .danger :
                (button === primary && button !== cancel ? .primary : .secondary)
            WorkspaceStyle.apply(style, to: button)
            if #available(macOS 26, *), button.hasDestructiveAction {
                button.tintProminence = .secondary
            }
            widths.append(max(86, ceil(button.intrinsicContentSize.width) + 16))
        }
        let total = widths.reduce(0,+) + gap * CGFloat(buttons.count - 1)
        let stacked = total > width
        let footerHeight = stacked ? CGFloat(buttons.count) * (actionHeight + 8) - 8 : actionHeight
        let formGap: CGFloat = compact ? 10 : 16
        let accessoryHeight = accessoryView.map { $0.frame.height + formGap } ?? 0
        scrolling?.documentView = nil
        scrolling?.removeFromSuperview()
        scrolling = nil
        if detail.superview !== root { root.addSubview(detail) }
        detail.isHidden = informativeText.isEmpty
        if !detail.isHidden {
            y += compact ? 8 : 14
            let height = textHeight(detail, text: informativeText, width: width)
            let available = max(70, 470 - y - accessoryHeight - footerHeight - 58)
            if height <= available {
                detail.frame = NSRect(x: margin, y: y, width: width, height: height)
                y += height
            } else {
                let scroll = NSScrollView(frame: NSRect(x: margin, y: y, width: width, height: available))
                scroll.drawsBackground = false
                scroll.hasVerticalScroller = true
                scroll.autohidesScrollers = false
                let contentWidth = min(width - 16, scroll.contentSize.width)
                let fullHeight = textHeight(detail, text: informativeText, width: contentWidth)
                detail.frame = NSRect(x: 0, y: 0, width: contentWidth, height: fullHeight)
                scroll.documentView = detail
                root.addSubview(scroll)
                scrolling = scroll
                y += available
            }
        }
        if let form = accessoryView {
            form.setFrameOrigin(NSPoint(x: margin + floor((width - form.frame.width) / 2), y: y + formGap))
            y += accessoryHeight
        }
        y += compact ? 12 : 20
        rule.frame = NSRect(x: margin, y: y, width: width, height: 1)
        y += 15
        var right = width + margin
        for (index, button) in buttons.enumerated() {
            let w = stacked ? width : widths[index]
            let x = stacked || (index == 2 && buttons.count == 3) ? margin : right - w
            button.frame = NSRect(x: x, y: y, width: w, height: actionHeight)
            if stacked { y += actionHeight + 8 }
            else { right -= w + gap }
        }
        window.setContentSize(NSSize(width: width + 2 * margin, height: y + (stacked ? -8 : actionHeight) + 20))
        let defaultButton = buttons.first { $0.keyEquivalent == "\r" && $0.keyEquivalentModifierMask.isEmpty }
        window.defaultButtonCell = defaultButton?.cell as? NSButtonCell
        window.recalculateKeyViewLoop()
        root.layoutSubtreeIfNeeded()
    }

    @discardableResult func runModal() -> NSApplication.ModalResponse {
        layout()
        finished = false
        window.center()
        defer { window.orderOut(nil) }
        return NSApp.runModal(for: window)
    }

    func beginSheetModal(for owner: NSWindow, completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        layout()
        finished = false
        owner.beginSheet(window) { [self] response in
            finished = true
            completionHandler(response)
        }
    }

    fileprivate func cancel() {
        if let cancelButton, cancelButton.isEnabled { cancelButton.performClick(nil) }
        else { finish(.cancel) }
    }

    @objc private func choose(_ sender: NSButton) {
        guard sender.isEnabled, let index = buttons.firstIndex(of: sender) else { return }
        finish(.init(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index))
    }

    private func finish(_ response: NSApplication.ModalResponse) {
        guard !finished else { return }
        if let owner = window.sheetParent {
            finished = true
            owner.endSheet(window, returnCode: response)
        } else if NSApp.modalWindow === window {
            finished = true
            NSApp.stopModal(withCode: response)
        }
    }
}

extension NSWindowController {
    /// Keep errors in the same presentation as the request that failed.
    func showWorkspaceError(_ error: Error) {
        let alert = WorkspaceStyle.alert("exclamationmark.triangle", warning: true)
        alert.messageText = "操作未完成"
        alert.informativeText = error.localizedDescription
        if let suggestion = (error as NSError).localizedRecoverySuggestion, !suggestion.isEmpty,
           !alert.informativeText.contains(suggestion) {
            alert.informativeText += "\n\n" + suggestion
        }
        alert.addButton(withTitle: "好")
        _ = alert.runModal()
    }
}

/// Related instructions stay together and use the same alignment as form fields.
@MainActor final class DialogSections: NSView {
    override var isFlipped: Bool { true }

    init(_ rows: [(symbol: String, heading: String, note: String)]) {
        let width: CGFloat = 396
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 1))
        var top: CGFloat = 0
        let inset: CGFloat = 48
        for (index, row) in rows.enumerated() {
            if index != 0 {
                let separator = NSBox(frame: NSRect(x: inset, y: top, width: width - inset - 16, height: 1))
                separator.boxType = .separator
                addSubview(separator)
            }
            top += 13
            let image = NSImageView(frame: NSRect(x: 13, y: top, width: 23, height: 20))
            image.image = WorkspaceStyle.icon(row.symbol, WorkspaceStyle.actionText, size: 16)
            image.setAccessibilityElement(false)
            addSubview(image)
            let title = WorkspaceStyle.text(row.heading, 13, .semibold)
            let measure = width - inset - 14
            title.frame = NSRect(x: inset, y: top, width: measure, height: 19)
            addSubview(title)
            let description = NSTextField(wrappingLabelWithString: row.note)
            description.font = .systemFont(ofSize: 12)
            description.textColor = .secondaryLabelColor
            description.preferredMaxLayoutWidth = measure
            description.frame = NSRect(x: inset, y: top + 22, width: measure, height: ceil(description.fittingSize.height) + 1)
            addSubview(description)
            top = description.frame.maxY + 13
        }
        setFrameSize(NSSize(width: width, height: top))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        WorkspaceStyle.box(bounds.insetBy(dx: 0.5, dy: 0.5), 12, WorkspaceStyle.surface, stroke: WorkspaceStyle.edge)
    }
}
