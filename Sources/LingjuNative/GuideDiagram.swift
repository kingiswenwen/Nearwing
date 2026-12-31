import AppKit

/// A fixed pair of Macs keeps the roles stable across topics. The link and
/// screen symbols show what changes hands and which way it travels.
@MainActor final class GuideDiagram: NSView {
    enum Direction { case toViewer, toHost, both }

    private let desktop = NSImageView()
    private let laptop = NSImageView()
    private let leftArrow = NSImageView()
    private let rightArrow = NSImageView()
    private(set) var direction = Direction.toViewer
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        leftArrow.image = WorkspaceStyle.icon("chevron.left", WorkspaceStyle.actionText, size: 13, weight: .bold)
        rightArrow.image = WorkspaceStyle.icon("chevron.right", WorkspaceStyle.actionText, size: 13, weight: .bold)
        desktop.frame = NSRect(x: 65, y: 21, width: 30, height: 25)
        laptop.frame = NSRect(x: frame.width - 95, y: 26, width: 30, height: 25)
        leftArrow.frame = NSRect(x: 146, y: 36, width: 16, height: 16)
        rightArrow.frame = NSRect(x: frame.width - 162, y: 36, width: 16, height: 16)
        for image in [desktop, laptop, leftArrow, rightArrow] {
            image.setAccessibilityElement(false)
            addSubview(image)
        }
        setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func configure(_ direction: Direction, left: String, right: String) {
        self.direction = direction
        desktop.image = WorkspaceStyle.icon(left, .white, size: 18, weight: .semibold)
        laptop.image = WorkspaceStyle.icon(right, .white, size: 18, weight: .semibold)
        leftArrow.isHidden = direction == .toViewer
        rightArrow.isHidden = direction == .toHost
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rim = WorkspaceStyle.adaptive(0x344865, 0xA9BDCF)
        let base = WorkspaceStyle.adaptive(0x90A6BF, 0x8499AF)
        let link = WorkspaceStyle.actionText
        let start = direction == .toViewer ? 152 : 160
        let end = Int(bounds.width) - (direction == .toHost ? 156 : 164)
        for x in stride(from: start, through: end, by: 8) {
            WorkspaceStyle.box(NSRect(x: x, y: 42, width: 4, height: 4), 2, link.withAlphaComponent(0.55))
        }

        func display(_ rect: NSRect, _ top: Int, _ bottom: Int) {
            WorkspaceStyle.box(rect, 6, rim)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 4, yRadius: 4)
            NSGradient(starting: WorkspaceStyle.ink(top), ending: WorkspaceStyle.ink(bottom))?.draw(in: path, angle: 55)
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            NSColor.white.withAlphaComponent(0.10).setFill()
            NSBezierPath(ovalIn: rect.offsetBy(dx: -18, dy: -23)).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        WorkspaceStyle.box(NSRect(x: 71, y: 56, width: 18, height: 11), 2, base)
        WorkspaceStyle.box(NSRect(x: 62, y: 65, width: 36, height: 3), 1.5, rim)
        display(NSRect(x: 40, y: 8, width: 80, height: 51), 0x0FAFBC, 0x055C94)
        let right = bounds.width - 80
        display(NSRect(x: right - 39, y: 13, width: 78, height: 50), 0x3588ED, 0x353FA8)
        WorkspaceStyle.box(NSRect(x: right - 47, y: 61, width: 94, height: 5), 2.5, base)
        WorkspaceStyle.box(NSRect(x: right - 11, y: 61, width: 22, height: 2), 1, rim)
    }
}
