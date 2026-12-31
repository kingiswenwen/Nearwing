import AppKit

@MainActor final class DeviceMenuButton: WorkspaceButton {
    weak var presentedMenu: DeviceMenuOverlay? {
        didSet { setAccessibilityExpanded(presentedMenu != nil) }
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard isEnabled, window != nil, !isHiddenOrHasHiddenAncestor else { return false }
        if presentedMenu == nil { _ = sendAction(action, to: target) }
        return presentedMenu != nil
    }

    override func accessibilityPerformPress() -> Bool {
        guard let presentedMenu else { return accessibilityPerformShowMenu() }
        presentedMenu.dismiss()
        return true
    }
}

// Keep the menu in the home window, outside the table's clipped, reusable cells.
// The same NSMenu supplies the commands, enabled states and device snapshots for right-click.
@MainActor final class DeviceMenuOverlay: NSView {
    let panel = WorkspaceStyle.card()
    private(set) var buttons: [WorkspaceButton] = []
    private let commands: NSMenu
    private weak var anchor: DeviceMenuButton?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(menu: NSMenu, anchor: DeviceMenuButton, in workspace: WorkspaceView) {
        commands = menu
        self.anchor = anchor
        super.init(frame: workspace.bounds)
        panel.titlePosition = .noTitle
        panel.contentViewMargins = .zero
        panel.setAccessibilityElement(true)
        panel.setAccessibilityRole(.menu)
        panel.setAccessibilityLabel(menu.title)
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
        panel.wantsLayer = true
        panel.shadow = shadow

        // Disabled controls may not receive hover events. Show the remedy in place.
        let width: CGFloat = 236
        let device = (anchor.superview as? DeviceCell)?.device
        let headerHeight: CGFloat = device == nil ? 0 : 52
        func itemHeight(_ item: NSMenuItem) -> CGFloat {
            if item.isSeparatorItem { return 9 }
            return !item.isEnabled && item.toolTip != nil ? 51 : 32
        }
        let height = menu.items.reduce(headerHeight + 12) { $0 + itemHeight($1) }
        let rect = anchor.convert(anchor.bounds, to: workspace)
        let safeTop = workspace.safeAreaInsets.top + 6
        let bottom = bounds.maxY - 8 - height
        var origin = NSPoint(x: rect.maxX - width, y: rect.maxY + 4)
        if origin.y > bottom {
            origin.y = rect.minY - height - 4
            if origin.y < safeTop {
                // At the middle of a short window neither vertical side fits.
                origin.x = rect.minX > width + 8 ? rect.minX - width - 4 : rect.maxX + 4
                origin.y = min(bottom, max(safeTop, rect.midY - height / 2))
            }
        }
        origin.x = min(bounds.width - width - 6, max(6, origin.x))
        panel.frame = NSRect(origin: origin, size: NSSize(width: width, height: height))
        addSubview(panel)

        // NSBox content coordinates have their origin at the bottom left.
        var top = height - 7
        if let device {
            let icon = DialogIcon(symbol: "desktopcomputer", size: 30)
            icon.setFrameOrigin(NSPoint(x: 12, y: top - 35))
            let alias = WorkspaceStyle.text(device.alias, 13, .semibold)
            alias.toolTip = device.alias
            alias.frame = NSRect(x: 49, y: top - 20, width: width - 64, height: 18)
            let number = WorkspaceStyle.text(Device.prettyID(device.id), 12, .regular, .secondaryLabelColor)
            number.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            number.frame = NSRect(x: 49, y: top - 38, width: width - 64, height: 17)
            let rule = NSBox(frame: NSRect(x: 12, y: top - 48, width: width - 26, height: 1))
            rule.boxType = .separator
            for view in [icon, alias, number, rule] { panel.contentView?.addSubview(view) }
            top -= headerHeight
        }
        for (index, item) in menu.items.enumerated() {
            if item.isSeparatorItem {
                let rule = NSBox(frame: NSRect(x: 12, y: top - 5, width: width - 26, height: 1))
                rule.boxType = .separator
                panel.contentView?.addSubview(rule)
                top -= 9
                continue
            }
            let button = WorkspaceButton(item.title, kind: .navigation, target: self, action: #selector(choose(_:)))
            button.frame = NSRect(x: 5, y: top - 32, width: width - 12, height: 32)
            button.tag = index
            button.isEnabled = item.isEnabled
            // System symbol images can have no registered NSImage name.
            button.image = item.image
            button.imagePosition = .imageLeading
            button.pointSize = 13
            if let tip = item.toolTip {
                WorkspaceStyle.help(button, tip)
                if !item.isEnabled {
                    let hint = WorkspaceStyle.text(tip, 12, .regular, .secondaryLabelColor)
                    hint.frame = NSRect(x: 43, y: top - 49, width: width - 52, height: 17)
                    panel.contentView?.addSubview(hint)
                }
            }
            button.setAccessibilityRole(.menuItem)
            panel.contentView?.addSubview(button)
            buttons.append(button)
            top -= itemHeight(item)
        }
        anchor.presentedMenu = self
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func dismiss() {
        guard let workspace = superview as? WorkspaceView else { return }
        workspace.deviceMenu = nil
        anchor?.presentedMenu = nil
        NSAccessibility.post(element: panel, notification: .uiElementDestroyed)
        if window?.firstResponder === self { window?.makeFirstResponder(workspace.table) }
        removeFromSuperview()
    }

    @objc private func choose(_ sender: NSButton) {
        guard superview != nil, sender.isEnabled else { return }
        dismiss()
        commands.performActionForItem(at: sender.tag)
    }

    override func mouseDown(with event: NSEvent) { dismiss() }
    override func rightMouseDown(with event: NSEvent) { dismiss() }
    override func scrollWheel(with event: NSEvent) { dismiss() }
    override func cancelOperation(_ sender: Any?) { dismiss() }

    override func keyDown(with event: NSEvent) {
        let enabled = buttons.filter(\.isEnabled)
        let current = enabled.firstIndex(where: \.chosen)
        switch event.keyCode {
        case 53: dismiss()
        case 36, 76, 49:
            if let current, !event.isARepeat { choose(enabled[current]) }
        case 125, 126, 48:
            guard !enabled.isEmpty else { return }
            let back = event.keyCode == 126 || (event.keyCode == 48 && event.modifierFlags.contains(.shift))
            let next = back ? (current ?? 0) - 1 : (current ?? -1) + 1
            let index = (next + enabled.count) % enabled.count
            for button in enabled { button.chosen = button === enabled[index] }
            NSAccessibility.post(element: enabled[index], notification: .focusedUIElementChanged)
        default: super.keyDown(with: event)
        }
    }
}
