import AppKit

/// Keep the full hit target and focus ring for prominent inputs. AppKit uses
/// the same drawing rect for the placeholder, the text and the field editor.
@MainActor final class CenteredTextField: NSTextField {
    private final class Cell: NSTextFieldCell {
        override func drawingRect(forBounds bounds: NSRect) -> NSRect {
            let extraHeight = max(0, bounds.height - super.cellSize.height)
            let line = bounds.insetBy(dx: min(5, bounds.width / 4), dy: extraHeight / 2)
            return super.drawingRect(forBounds: line)
        }
    }

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set { super.cellClass = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        controlSize = .large
        bezelStyle = .roundedBezel
        cell?.isScrollable = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }
}
