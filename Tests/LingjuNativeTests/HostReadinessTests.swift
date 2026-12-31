import AppKit
import Testing

@testable import LingjuNative

struct HostReadinessTests {
    func ready() throws -> HostReadiness {
        var value = HostReadiness()
        value.server = .configured
        value.mode = .unattended
        value.password = .stored
        value.displayCount = 2
        value.recording = true
        value.wantsInput = true
        value.accessibility = true
        value.transport = .registered
        return value
    }

    @Test func emptyProfileKeepsTheComputerOfflineAndGivesLocalSteps() {
        let report = HostReadiness()
        #expect(!report.canAccept && !report.canStart && !report.canRestoreOnLogin)
        #expect(report.steps.count == 9)
        #expect(report.summary.contains("离线") && report.summary.contains("每次询问"))
        #expect(!report.summary.contains("已登记"))
    }

    @Test func registeredIsDifferentFromReadyToStartOrResumeAfterLogin() throws {
        var report = try ready()
        #expect(report.canAccept && !report.canStart && !report.canRestoreOnLogin)
        report.login = .enabled
        #expect(!report.canRestoreOnLogin)
        report.resume = .confirmed
        #expect(report.canRestoreOnLogin)
        report.login = .approval
        #expect(report.canAccept && !report.canRestoreOnLogin)
        report.login = .unavailable
        #expect(!report.canRestoreOnLogin)
        report.transport = .disabled
        report.password = .draft
        report.resume = .requested
        report.login = .enabled
        #expect(report.canStart && !report.canAccept && !report.canRestoreOnLogin)
        #expect(report.summary.contains("尚未保存"))
    }

    @Test func permissionAndSessionChangesNeverProduceAFalseSuccess() throws {
        var report = try ready()
        for state: HostReadiness.Transport in [
            .registering, .cooldown, .paused, .waitingForDisplay, .busy, .disabled
        ] {
            report.transport = state
            #expect(!report.canAccept)
        }
        report.transport = .registered
        report.accessibility = false
        #expect(!report.canAccept)
        report.wantsInput = false
        #expect(report.canAccept && report.summary.contains("仅查看"))
        report.recording = false
        #expect(!report.canAccept)
        report.recording = true
        report.displayCount = 0
        #expect(!report.canAccept)
        report.displayCount = 1
        report.mode = .ask
        #expect(!report.canAccept)
        report.mode = .files
        #expect(!report.canAccept && !report.canStart)
        report.mode = .unattended
        report.password = .draft
        #expect(!report.canAccept)
        report.password = .locked
        #expect(!report.canAccept)
        report.password = .stored
        report.server = .unsupportedProxy
        #expect(!report.canAccept && report.summary.contains("代理"))
    }

    @Test func temporaryPickerReadinessNeverCountsAsLoginRecovery() throws {
        var report = try ready()
        report.recording = false
        report.login = .enabled
        report.trustedViewer = true
        report.temporarySelection = true
        #expect(!report.canAccept)
        report.displayCount = 1
        #expect(report.canAccept && !report.canRestoreOnLogin)
        #expect(report.summary.contains("系统选屏") && report.summary.contains("已配对"))
        report.resume = .confirmed
        #expect(!report.canAccept && !report.canRestoreOnLogin)
    }

    @MainActor @Test func hiddenInspectorUpdatesWithoutShowingWindowsOrRetainingPriorResults() throws {
        _ = NSApplication.shared
        let panel = HostReadinessPanel()
        defer { panel.close() }
        var report = try ready()
        panel.render(report)
        #expect(panel.summary == report.summary)
        #expect(panel.window?.isVisible == false)
        report.transport = .waitingForDisplay
        panel.render(report)
        #expect(panel.summary == report.summary && panel.summary.contains("原显示器"))
        #expect(panel.window?.isVisible == false)
    }
}

extension HostReadinessTests {
    @Test func launchAdviceDistinguishesASavedChoiceFromMissingPermissions() throws {
        var report = try ready()
        report.login = .enabled
        report.resume = .confirmed
        report.displayCount = 0
        report.transport = .waitingForDisplay
        #expect(!report.canRestoreOnLogin)
        #expect(!report.launchNote.contains("还需开启登录项"))
        report.displayCount = 1
        report.transport = .registered
        report.resume = .invalidated
        #expect(!report.canAccept && !report.canRestoreOnLogin)
        #expect(report.summary.contains("恢复授权已更改"))
    }
}

extension HostReadinessTests {
    @MainActor @Test func journalIsReadOnlyUntilTheOwnerClicksClearAndCanReturnToPreflight() throws {
        _ = NSApplication.shared
        let panel = HostReadinessPanel()
        defer { panel.close() }
        var log = HostHistory()
        log.record(.cooldown)
        panel.readHistory = { log }
        panel.onClear = { log.clear() }
        let report = try ready()
        panel.render(report)
        #expect(panel.displayedHistory == nil)
        panel.switchHistory()
        let buttons = try #require(panel.window?.contentView).hostFormItems.compactMap { $0 as? NSButton }
        let clear = try #require(buttons.first { $0.title == "清空记录" })
        #expect(clear.hasDestructiveAction && clear.isEnabled && clear.bezelColor == WorkspaceStyle.danger)
        #expect(panel.displayedHistory?.contains("暂缓接听") == true)
        #expect(log.entries.count == 1 && panel.window?.isVisible == false)
        log.record(.offline)
        panel.render(report)
        #expect(panel.displayedHistory?.contains("注册暂不可用") == true)
        clear.performClick(nil)
        #expect(log.entries.isEmpty && panel.displayedHistory?.contains("暂无记录") == true)
        #expect(!clear.isEnabled && clear.bezelColor == nil)
        panel.switchHistory()
        #expect(panel.displayedHistory == nil && panel.summary == report.summary)
    }
}
