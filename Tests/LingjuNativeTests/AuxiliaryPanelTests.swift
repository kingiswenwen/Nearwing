import AppKit
import Testing

@testable import LingjuNative

@MainActor
struct AuxiliaryPanelTests {
    @Test func networkResultGrowsForTwoInterfacesAndReturnsToItsCompactSize() async throws {
        _ = NSApplication.shared
        let panel = NetworkCheckPanel()
        defer { panel.close() }
        let window = try #require(panel.window)
        let root = try #require(window.contentView)
        #expect(window.title.hasPrefix("检查直连条件"))
        let labels = root.subviews.compactMap { $0 as? NSTextField }
        #expect(labels.contains { $0.stringValue.contains("不会连接对方") })
        #expect(labels.contains { $0.stringValue.contains("画面 → 会话诊断") })
        let header = try #require(root.subviews.compactMap { $0 as? DialogIcon }.first)
        let field = try #require(root.subviews.compactMap { $0 as? NSTextField }.first {
            $0.accessibilityIdentifier() == "network-result"
        })
        let retry = try #require(root.subviews.compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == "network-recheck"
        })
        panel.onRecheck = {}
        let compact = window.frame
        let topInset = root.bounds.maxY - header.frame.maxY
        let result = "本机网络一\n网关未响应\n\n本机网络二\n网关有响应"
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            panel.start(configured: true) { result }
            for _ in 0..<100 where panel.running { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!panel.running && retry.isEnabled && panel.result == result)
            #expect(window.frame.height > compact.height && window.frame.maxY == compact.maxY)
            #expect(root.bounds.maxY - header.frame.maxY == topInset)
            let bounds = NSRect(x: 0, y: 0, width: field.bounds.width, height: 1000)
            let required = try #require(field.cell?.cellSize(forBounds: bounds))
            #expect(field.bounds.height >= required.height)
            #expect(root.bounds.contains(field.frame) && !field.frame.intersects(retry.frame))
            panel.start(configured: false) { Issue.record("Unexpected check while offline"); return "" }
            #expect(!retry.isEnabled && window.frame == compact && !window.isVisible)
            #expect(panel.result.contains("按地址连接可跳过"))
            #expect(root.bounds.maxY - header.frame.maxY == topInset)
        }
    }
}
