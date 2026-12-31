import AppKit

/// A disposable host using the production updater. It never opens Nearwing's real profile.
@main @MainActor
private final class UpgradeProbe: NSObject, NSApplicationDelegate {
    private var updater: NearwingUpdater?
    private var finished = false

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let delegate = UpgradeProbe()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard Bundle.main.bundleIdentifier?.hasPrefix("test.nearwing.update.probe") == true,
              let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              URL(string: feed)?.host == "127.0.0.1" else {
            finish("unexpected bundle")
            return
        }
        let profile = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("settings.json")
        guard let settings = try? Data(contentsOf: profile), settings == Data(#"{"offline":true}"#.utf8) else {
            finish("profile changed")
            return
        }
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "2" {
            finish("updated")
            return
        }

        let mode = CommandLine.arguments.last
        if mode == "notify-only" {
            // Simulate unchecking automatic downloads in Sparkle's own dialog.
            UserDefaults.standard.set(false, forKey: "SUAutomaticallyUpdate")
            UserDefaults.standard.set(Date(), forKey: "SULastCheckTime")
        }
        let policy = UpdatePolicy(configured: mode != "offline", enabled: mode != "disabled")
        let updater = NearwingUpdater(policy: { policy }, blocksRestart: { false })
        self.updater = updater
        updater.onStagedChange = { [weak self] staged in
            guard staged else { return }
            // Verify that the running app has not been replaced. Read the
            // actual file, not Bundle's cached version.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let path = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
                guard let data = try? Data(contentsOf: path),
                      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      info["CFBundleVersion"] as? String == "1" else {
                    self?.finish("installed too early")
                    return
                }
                self?.finish("ready")
            }
        }
        updater.onAbort = { [weak self] error in
            var codes = [String]()
            var reason: NSError? = error
            while let value = reason, codes.count < 5 {
                codes.append("\(value.domain).\(value.code)")
                reason = value.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            self?.finish("rejected " + codes.joined(separator: "/"))
        }
        updater.synchronize()
        if mode == "notify-only" {
            updater.synchronize()
            guard UserDefaults.standard.object(forKey: "SUAutomaticallyUpdate") as? Bool == false else {
                finish("download preference changed")
                return
            }
        }
        if !policy.automatic || mode == "notify-only" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.finish("idle") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.finish("timeout") }
    }

    private func finish(_ message: String) {
        guard !finished else { return }
        finished = true
        print(message)
        NSApp.terminate(nil)
    }
}
