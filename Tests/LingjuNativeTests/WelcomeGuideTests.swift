import AppKit
import Testing
@testable import LingjuNative

@MainActor
struct WelcomeGuideTests {
    @Test func theTourRemembersOnlyDismissalAndCanBeReopened() throws {
        _ = NSApplication.shared
        let suite = "NearwingGuideTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(WelcomeGuide.shouldPresent(in: defaults))
        for exit in ["跳过", "关闭", "Esc", "完成"] {
            let guide = WelcomeGuide()
            let root = try #require(guide.window?.contentView)
            let topics = try #require(root.subviews.compactMap { $0 as? NSSegmentedControl }.first)
            let buttons = root.subviews.compactMap { $0 as? NSButton }
            let back = try #require(buttons.first { $0.title == "上一步" })
            let forward = try #require(buttons.first { $0.title == "下一步" })
            let skip = try #require(buttons.first { $0.title == "跳过" })
            var dismissals = 0
            guide.onClose = {
                dismissals += 1
                WelcomeGuide.markSeen(in: defaults)
            }
            #expect(topics.selectedSegment == 0 && !back.isEnabled)
            forward.performClick(nil)
            #expect(topics.selectedSegment == 1 && back.isEnabled)
            back.performClick(nil)
            #expect(topics.selectedSegment == 0)
            #expect(dismissals == 0)
            if exit == "跳过" { #expect(WelcomeGuide.shouldPresent(in: defaults)) }
            switch exit {
            case "跳过": skip.performClick(nil)
            case "关闭": guide.window?.close()
            case "Esc": guide.cancelOperation(nil)
            default:
                for _ in 1..<topics.segmentCount { forward.performClick(nil) }
                #expect(forward.title == "完成" && skip.isHidden && dismissals == 0)
                forward.performClick(nil)
            }
            #expect(dismissals == 1 && !WelcomeGuide.shouldPresent(in: defaults))
            guide.close()
            #expect(dismissals == 1)
            let saved = try #require(defaults.persistentDomain(forName: suite))
            #expect(saved.count == 1 && saved.values.first as? Bool == true)
        }
    }

    @Test func allChaptersAreReadableWithHelpAndNoOverlappingControls() throws {
        _ = NSApplication.shared
        let guide = WelcomeGuide()
        defer { guide.close() }
        let window = try #require(guide.window)
        let root = try #require(window.contentView)
        let topics = try #require(root.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        #expect(topics.segmentCount == 6)
        for mode in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: mode)
            var headings = Set<String>()
            var instructions = ""
            for index in 0..<topics.segmentCount {
                topics.selectedSegment = index
                #expect(topics.sendAction(topics.action, to: topics.target))
                #expect(topics.toolTip(forSegment: index)?.isEmpty == false)
                root.layoutSubtreeIfNeeded()
                let elements = root.subviews.compactMap { $0 as? NSControl }.filter { !$0.isHidden }
                for (offset, element) in elements.enumerated() {
                    #expect(!element.frame.isEmpty && root.bounds.contains(element.frame))
                    #expect(!elements.dropFirst(offset + 1).contains { element.frame.intersects($0.frame) })
                    if let label = element as? NSTextField {
                        let rect = NSRect(x: 0, y: 0, width: label.frame.width, height: 1_000)
                        let required = try #require(label.cell?.cellSize(forBounds: rect))
                        #expect(required.height <= label.frame.height && required.width <= label.frame.width)
                        if label.font == WorkspaceStyle.heading { headings.insert(label.stringValue) }
                        instructions += label.stringValue
                    } else if let icon = element as? NSImageView {
                        #expect(icon.image != nil)
                    } else if element is NSButton || element is NSSegmentedControl {
                        #expect(element.toolTip?.isEmpty == false && element.accessibilityHelp() == element.toolTip)
                    }
                }
            }
            #expect(headings.count == topics.segmentCount)
            for term in ["被控设置", "添加设备", "配对公钥", "访问权限", "剪贴板", "系统声音", "单文件传输", "停止被控"] {
                #expect(instructions.contains(term))
            }
        }
    }
}
