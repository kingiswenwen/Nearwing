import AppKit
import Testing
@testable import LingjuNative

@MainActor
struct WelcomeGuideTests {
    @Test func browsingTheTourRemembersOnlyDismissalAndCanBeReopened() throws {
        _ = NSApplication.shared
        let suite = "NearwingGuideTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(WelcomeGuide.shouldPresent(in: defaults))
        for exit in ["跳过", "关闭", "Esc"] {
            let guide = WelcomeGuide(progressStore: defaults)
            let root = try #require(guide.window?.contentView)
            let topics = try #require(root.subviews.compactMap { $0 as? NSSegmentedControl }.first)
            let skip = try #require(root.subviews.compactMap { $0 as? NSButton }.first { $0.title == "跳过" })
            var dismissals = 0
            guide.onClose = {
                dismissals += 1
                WelcomeGuide.markSeen(in: defaults)
            }
            guide.onNavigate = { _ in Issue.record("Browsing and skipping should not navigate") }
            #expect(topics.selectedSegment == 0)
            topics.selectedSegment = topics.segmentCount - 1
            #expect(topics.sendAction(topics.action, to: topics.target))
            #expect(dismissals == 0)
            if exit == "跳过" { #expect(WelcomeGuide.shouldPresent(in: defaults)) }
            switch exit {
            case "跳过": skip.performClick(nil)
            case "关闭": guide.window?.close()
            default: guide.cancelOperation(nil)
            }
            #expect(dismissals == 1 && !WelcomeGuide.shouldPresent(in: defaults))
            guide.close()
            #expect(dismissals == 1)
            let saved = try #require(defaults.persistentDomain(forName: suite))
            #expect(saved.count == 1 && saved.values.first as? Bool == true)
        }
    }

    @Test func manualChecksAreIndependentByTopicAndSurviveReopening() throws {
        _ = NSApplication.shared
        let suite = "NearwingGuideTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let guide = WelcomeGuide(progressStore: defaults)
        let root = try #require(guide.window?.contentView)
        let topics = try #require(root.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        let checks = root.subviews.compactMap { $0 as? WorkspaceCheckbox }
        let progress = try #require(root.subviews.compactMap { $0 as? NSTextField }.first {
            $0.stringValue.contains("手动核对")
        })
        let dismiss = try #require(root.subviews.compactMap { $0 as? WorkspaceButton }.first {
            $0.keyEquivalent == "\u{1b}"
        })
        guide.onNavigate = { _ in Issue.record("Checking a step should not navigate") }
        #expect(checks.count == 3 && checks.allSatisfy { $0.state == .off })
        #expect(progress.stringValue.contains("已完成 0/3"))
        for (index, check) in checks.enumerated() {
            check.performClick(nil)
            #expect(check.state == .on && check.title == "已完成")
            #expect(progress.stringValue.contains("已完成 \(index + 1)/3"))
        }
        #expect(dismiss.title == "完成")
        topics.selectedSegment = 1
        #expect(topics.sendAction(topics.action, to: topics.target))
        #expect(progress.stringValue.contains("已完成 0/3") && dismiss.title == "跳过")
        #expect(checks.allSatisfy { $0.state == .off && $0.title == "标记完成" })
        topics.selectedSegment = 0
        #expect(topics.sendAction(topics.action, to: topics.target))
        #expect(checks.allSatisfy { $0.state == .on })
        checks[1].performClick(nil)
        #expect(progress.stringValue.contains("已完成 2/3"))
        #expect(WelcomeGuide.shouldPresent(in: defaults))
        guide.cancelOperation(nil)
        let reopened = WelcomeGuide(progressStore: defaults)
        defer { reopened.close() }
        let restored = try #require(reopened.window?.contentView).subviews.compactMap { $0 as? WorkspaceCheckbox }
        #expect(restored.map(\.state) == [.on, .off, .on])
    }

    @Test func theThreeStepsAndOptionalShortcutsDismissBeforeOpeningOnlyTheirDestination() throws {
        _ = NSApplication.shared
        let expected: [[WelcomeGuide.Destination]] = [
            [.server, .host, .connect], [.direct], [.permissions, .host, .connect],
            [.host, .devices], [.permissions, .host, .files],
        ]
        for (topic, destinations) in expected.enumerated() {
            for (row, destination) in destinations.enumerated() {
                let guide = WelcomeGuide()
                let root = try #require(guide.window?.contentView)
                let topics = try #require(root.subviews.compactMap { $0 as? NSSegmentedControl }.first)
                #expect(topics.segmentCount == expected.count)
                var closed = false
                var opened: [WelcomeGuide.Destination] = []
                guide.onClose = { closed = true }
                guide.onNavigate = { target in
                    #expect(closed)
                    opened.append(target)
                }
                topics.selectedSegment = topic
                #expect(topics.sendAction(topics.action, to: topics.target))
                let actions = root.subviews.compactMap { $0 as? WorkspaceButton }
                    .filter { !$0.isHidden && $0.title != "跳过" }.sorted { $0.tag < $1.tag }
                #expect(actions.map(\.title) == destinations.map(\.title))
                #expect(actions.allSatisfy { $0.kind == .secondary && $0.isBordered && $0.controlSize == .large })
                #expect(actions.allSatisfy { $0.frame.height == WorkspaceStyle.actionHeight })
                #expect(!closed && opened.isEmpty)
                let action = try #require(actions.first { $0.tag == row })
                action.performClick(nil)
                #expect(closed && opened == [destination])
                #expect(guide.onNavigate == nil && guide.onClose == nil)
            }
        }
    }

    @Test func allChaptersAreReadableWithHelpAndNoOverlappingControls() throws {
        _ = NSApplication.shared
        let guide = WelcomeGuide()
        defer { guide.close() }
        let window = try #require(guide.window)
        let root = try #require(window.contentView)
        #expect(root.bounds.width <= 640 && root.bounds.height <= 440)
        let topics = try #require(root.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        #expect(topics.segmentStyle == .rounded && topics.segmentDistribution == .fillEqually)
        for mode in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: mode)
            var headings = Set<String>()
            var instructions = ""
            for index in 0..<topics.segmentCount {
                topics.selectedSegment = index
                #expect(topics.sendAction(topics.action, to: topics.target))
                #expect(topics.selectedSegment == index)
                #expect(topics.toolTip(forSegment: index)?.isEmpty == false)
                root.layoutSubtreeIfNeeded()
                let elements = root.subviews.compactMap { $0 as? NSControl }.filter { !$0.isHidden }
                let stepLabels = elements.compactMap { ($0 as? NSTextField)?.accessibilityLabel() }
                for step in 1...3 {
                    #expect(stepLabels.filter { $0.hasPrefix("第\(step)步") }.count == 1)
                }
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
                if index == 0 {
                    for term in ["两台 Mac", "公钥指纹", "共享屏幕的 Mac", "开始被控", "手边的 Mac", "仅查看", "也点「仅查看」"] {
                        #expect(instructions.contains(term))
                    }
                }
            }
            #expect(headings.count == topics.segmentCount)
            for term in ["被控设置", "添加设备", "配对公钥", "访问权限", "剪贴板", "系统声音", "单文件传输", "停止被控",
                         "日常办公", "完整控制", "仅发测试图", "校验码"] {
                #expect(instructions.contains(term))
            }
        }
    }
}
