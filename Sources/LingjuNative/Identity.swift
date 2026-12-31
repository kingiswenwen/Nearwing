import AppKit

/// Keep the product name independent from existing on-disk and keychain IDs.
enum Identity {
    static let chinese = "邻翼远程"
    static let english = "NearWing"
    static let name = english
    static let expectedBundleName = name + ".app"
    static let slogan = "远处的电脑，近在手边。"
    static let tagline = "Your desktop, within reach."

    @MainActor static var appIcon: NSImage? { NSImage(named: "Nearwing") }

    @MainActor static func template(_ name: String, height: CGFloat) -> NSImage? {
        guard let source = NSImage(named: name), source.size.height > 0,
            let result = source.copy() as? NSImage
        else { return nil }
        result.size = NSSize(width: source.size.width * height / source.size.height, height: height)
        result.isTemplate = true
        return result
    }

    @MainActor static let menuIcon = template("Nearwing-Status", height: 18)

    @MainActor static func aboutCredits() -> NSAttributedString {
        let copy = NSMutableAttributedString(
            string: slogan + "\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.labelColor,
            ])
        copy.append(
            NSAttributedString(
                string: tagline,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
                ]))
        let repository = URL(string: "https://github.com/kingiswenwen/Nearwing")!
        for (label, path) in [("源代码", ""), ("AGPL-3.0 许可", "blob/main/LICENSE"),
                              ("第三方声明", "blob/main/THIRD_PARTY_NOTICES.md")] {
            copy.append(NSAttributedString(string: path.isEmpty ? "\n" : "    "))
            let url = path.isEmpty ? repository : repository.appendingPathComponent(path)
            copy.append(NSAttributedString(string: label, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .link: url, .foregroundColor: NSColor.linkColor,
            ]))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 4
        copy.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: copy.length))
        return copy
    }

    @MainActor static func showAbout() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.applicationName: name, .credits: aboutCredits()]
        if let appIcon { options[.applicationIcon] = appIcon }
        NSApplication.shared.orderFrontStandardAboutPanel(options: options)
    }
}

@MainActor
final class BrandHeader: NSView {
    private let symbol = NSImageView()
    private let word = NSImageView()
    private let english = NSTextField(labelWithString: Identity.english)
    private let subtitle = NSTextField(labelWithString: Identity.chinese)
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        symbol.image = Identity.appIcon
        symbol.imageScaling = .scaleProportionallyUpOrDown
        word.image = Identity.template("Nearwing-Wordmark", height: 18)
        word.imageScaling = .scaleProportionallyUpOrDown
        word.imageAlignment = .alignLeft
        word.contentTintColor = .labelColor
        english.font = .systemFont(ofSize: 16, weight: .semibold)
        english.isHidden = word.image != nil
        subtitle.font = .systemFont(ofSize: 12, weight: .medium)
        subtitle.textColor = .secondaryLabelColor
        for view: NSView in [symbol, word, english, subtitle] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(Identity.name)
        toolTip = Identity.slogan
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        symbol.frame = NSRect(x: 4, y: 6, width: 44, height: 44)
        let width = min(94, max(1, bounds.width - 56))
        word.frame = NSRect(x: 54, y: 9, width: width, height: 18)
        english.frame = NSRect(x: 52, y: 6, width: width + 4, height: 23)
        subtitle.frame = NSRect(x: 52, y: 30, width: width + 4, height: 18)
    }
}
