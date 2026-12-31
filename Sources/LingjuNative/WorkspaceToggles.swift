import AppKit

/// Retain AppKit's thumb, tracking and accessibility. Give the translucent
/// off track enough contrast on both a white form and a dark window.
@MainActor final class WorkspaceSwitch: NSSwitch {
    override var state: NSControl.StateValue { didSet { updateTrack() } }
    override var isEnabled: Bool { didSet { updateTrack() } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            wantsLayer = true
            updateTrack()
        }
    }

    override func layout() {
        super.layout()
        updateTrack()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTrack()
    }

    private func updateTrack() {
        guard let layer else { return }
        let off = state == .off
        layer.cornerRadius = bounds.height / 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = off ? NSColor.labelColor.withAlphaComponent(isEnabled ? 0.37 : 0.14).cgColor : nil
        }
    }
}

/// Only outline the empty box. Let AppKit paint the check, title, keyboard
/// focus and highlights and determine the glyph position for the OS and size.
@MainActor final class WorkspaceCheckbox: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard state == .off, let rect = cell?.imageRect(forBounds: bounds), !rect.isEmpty else { return }
        let box = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        NSColor.labelColor.withAlphaComponent(isEnabled ? 0.53 : 0.39).setStroke()
        box.lineWidth = 1
        box.stroke()
    }
}
