#if NEARWING_SPARKLE
import AppKit
import Sparkle

/// Download signed fixes in the background. Sparkle installs them at normal
/// termination; it is never asked to quit the app on behalf of a timer.
@MainActor
final class NearwingUpdater: NSObject, SPUUpdaterDelegate {
    private let policy: () -> UpdatePolicy
    private let blocksRestart: () -> Bool
    private lazy var driver = SPUStandardUserDriver(hostBundle: .main, delegate: nil)
    private lazy var updater = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                                         userDriver: driver, delegate: self)
    #if NEARWING_UPDATE_SMOKE
    var onAbort: ((NSError) -> Void)?
    #endif
    var onStagedChange: ((Bool) -> Void)?
    var showNotice: ((String, String) -> Void)?
    private var started = false
    private var relaunching = false
    private var previousPreference: Bool?

    init(policy: @escaping () -> UpdatePolicy, blocksRestart: @escaping () -> Bool) {
        self.policy = policy
        self.blocksRestart = blocksRestart
    }

    /// The settings window saves the user's preference together with the
    /// rest of their profile. Do not start a scheduler on a fresh offline Mac.
    func synchronize() {
        let current = policy()
        let optedIn = previousPreference == false && current.enabled
        previousPreference = current.enabled
        guard current.automatic || started else { return }
        do { try configure(automatic: current.automatic, optedIn: optedIn) }
        catch { NSLog("NearWing could not start the update service.") }
    }

    private func configure(automatic: Bool, optedIn: Bool = false) throws {
        let launching = !started
        if launching {
            try updater.start()
            started = true
        }
        if updater.automaticallyChecksForUpdates != automatic {
            updater.automaticallyChecksForUpdates = automatic
        }
        // Sparkle also offers a download checkbox. Respect opting out there
        // across launches and unrelated saves. Only an explicit opt-in in
        // Nearwing should change that choice.
        if automatic && optedIn && !updater.automaticallyDownloadsUpdates {
            updater.automaticallyDownloadsUpdates = true
        }
        if launching && automatic && updater.lastUpdateCheckDate == nil {
            updater.checkForUpdatesInBackground()
        }
    }

    @objc func checkForUpdates() {
        guard !blocksRestart() else {
            showNotice?("暂缓更新", "请先结束远程桌面和文件传输，停止被控并处理未保存的更改。")
            return
        }
        do { try configure(automatic: policy().automatic) }
        catch {
            showNotice?("暂时无法检查更新", "请确认已将正式版本放入「应用程序」文件夹，再重新打开邻翼。")
            return
        }
        if updater.canCheckForUpdates { updater.checkForUpdates() }
        else { showNotice?("正在更新", "当前检查或下载完成后，请再试一次。") }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        onStagedChange?(true)
        // Sparkle retains the staged install until normal termination.
        return false
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip { onStagedChange?(false) }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        // Read the signed app's feed exclusively, never a UserDefaults override.
        Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard policy().permitsCheck(manual: updateCheck == .updates) else { throw UpdateError.offline }
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard policy().permitsCheck(manual: updateCheck == .updates) else { throw UpdateError.offline }
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              UpdatePolicy.permitsArchive(installedBuild: build, offeredBuild: item.versionString,
                                          signatureValid: item.signingValidationStatus == .succeeded,
                                          application: item.installationType == "application",
                                          url: item.fileURL)
        else { throw UpdateError.invalidRelease }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        !blocksRestart()
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { relaunching = true }

    /// Check again when AppKit processes the quit request. A new session can
    /// have started between the install decision and the termination event.
    func mayTerminate() -> Bool {
        guard relaunching else { return true }
        relaunching = false
        return !blocksRestart()
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        relaunching = false
        #if NEARWING_UPDATE_SMOKE
        onAbort?(error as NSError)
        #endif
    }

    private enum UpdateError: LocalizedError {
        case offline, invalidRelease
        var errorDescription: String? {
            switch self {
            case .offline: "自动更新已暂停。"
            case .invalidRelease: "更新来源或版本未通过验证，已保留当前版本。"
            }
        }
    }
}
#endif
