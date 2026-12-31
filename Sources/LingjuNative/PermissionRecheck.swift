@preconcurrency import ApplicationServices
import Foundation
import Security

extension PermissionReport {
    // Request exactly the scope that the UI reports. Only a local click
    // requests AX. A prompt is asynchronous and its return is never a grant.
    static func allAppsOptions(prompt: Bool) -> [String: Any] {
        var options: [String: Any] = [:]
        if #available(macOS 27.3, *) {
            options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = kAXTrustedCheckTargetAllApplications
        }
        if prompt { options[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] = true }
        return options
    }

    static func allAppsTrusted() -> Bool {
        AXIsProcessTrustedWithOptions(allAppsOptions(prompt: false) as CFDictionary)
    }

    @MainActor static func promptForAllApps() {
        _ = AXIsProcessTrustedWithOptions(allAppsOptions(prompt: true) as CFDictionary)
    }

    // Read the running code, not a second bundle at a similar path. Do not
    // display certificate subjects, team identifiers or personal directories.
    static func signingLabel() -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        let failed = "未读取到当前签名"
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let fields = info as? [String: Any],
              let hash = fields[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty,
              let flags = fields[kSecCodeInfoFlags as String] as? UInt32 else { return failed }
        let kind = (flags & SecCodeSignatureFlags.adhoc.rawValue) == 0 ? "证书签名" : "临时签名"
        return kind + " · CDHash " + hash.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func currentProcess() -> PermissionReport {
        PermissionReport(recording: CGPreflightScreenCaptureAccess(), trusted: allAppsTrusted(),
                         post: CGPreflightPostEventAccess())
    }

    // Dedicated success range so a generic exit status is never a result.
    var probeCode: Int32 { 64 | (recording ? 1 : 0) | (trusted ? 2 : 0) | (post ? 4 : 0) }
    init?(probeCode: Int32) {
        guard (64...71).contains(probeCode) else { return nil }
        self.init(recording: probeCode & 1 != 0, trusted: probeCode & 2 != 0, post: probeCode & 4 != 0)
    }

    static let probeArgument = "--nearwing-permission-preflight"
    static func readInFreshProcess() -> PermissionReport? {
        guard let executable = Bundle.main.executableURL else { return nil }
        let child = Process()
        child.executableURL = executable
        child.arguments = [probeArgument]
        child.environment = [:]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in finished.signal() }
        do { try child.run() } catch { return nil }
        guard finished.wait(timeout: .now() + 4) == .success else {
            if child.isRunning { child.terminate() }
            return nil
        }
        guard child.terminationReason == .exit else { return nil }
        return PermissionReport(probeCode: child.terminationStatus)
    }
}

/// Never retain a grant. Each use must still pass the current process's
/// preflight. A disagreement can only block the corresponding permission.
@MainActor
final class PermissionRecheck {
    private(set) var conflicts: Int32 = 0
    private(set) var running = false
    private(set) var unavailable = false
    private(set) var checkedAt: Date?
    private var repeatRequested = false
    let screen = ScreenVerification()
    var changed: (() -> Void)?

    init() {
        screen.changed = { [weak self] in self?.changed?() }
    }

    var permitsScreen: Bool { conflicts & 1 == 0 }
    var permitsPost: Bool { conflicts & 4 == 0 }

    func compare(current: PermissionReport, separate: PermissionReport?) {
        unavailable = separate == nil
        if let separate { conflicts = current.probeCode ^ separate.probeCode }
        checkedAt = Date()
    }

    func refresh() {
        guard !running else { repeatRequested = true; return }
        running = true
        changed?()
        Task { [weak self] in
            let fresh = await Task.detached(priority: .userInitiated) { PermissionReport.readInFreshProcess() }.value
            guard let self else { return }
            running = false
            if repeatRequested {
                repeatRequested = false
                refresh()
                return
            }
            compare(current: .currentProcess(), separate: fresh)
            changed?()
        }
    }

    var label: String {
        if running { return "正在用同一副本复核…" }
        guard let checkedAt else { return "按 ⌘R 复核当前进程与同一副本的新进程。" }
        let time = checkedAt.formatted(date: .omitted, time: .standard)
        if unavailable { return "复核未完成 · \(time)　请重试，不会因此新增授权。" }
        if conflicts != 0 { return "读数不一致 · \(time)　请退出其他副本并重开当前版本。" }
        return "两次系统查询一致 · \(time)　以本次运行的系统读数为准。"
    }
}
