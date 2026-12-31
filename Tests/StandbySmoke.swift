import AppKit
import Darwin

// No Keychain queries, system login items, real displays, input, or sockets.
// Only this test executable can instantiate these in-memory dependencies.
private final class StandbyVault: HostSecrets {
    var data: Data?
    var locked = false
    var interactive = 0
    func load(_ key: String, interactive: Bool) throws -> Data? {
        if interactive { self.interactive += 1 }
        guard !locked else { throw HostIssue.keychainLocked }
        return data
    }
    func save(_ value: Data, key: String) throws { data = value }
    func remove(_ key: String) throws { data = nil }
}

@MainActor private final class StandbyLogin: HostLoginItem {
    var state: LoginItemState { .disabled }
    func change(_ enabled: Bool) async throws { throw HostIssue.interrupted }
    func manage() { exit(2) }
}

@MainActor private final class StandbyTransport: HostTransport {
    private var read: CheckedContinuation<HostNotice, Error>?
    private var connected = false
    private var closed = false
    func next() async throws -> HostNotice {
        guard !closed else { throw CancellationError() }
        if !connected {
            connected = true
            return try HostNotice.parse(Data(#"{"kind":"registered"}"#.utf8))
        }
        return try await withCheckedThrowingContinuation { read = $0 }
    }
    func send(_ data: Data) { exit(3) }
    func stop() {
        closed = true
        read?.resume(throwing: CancellationError())
        read = nil
    }
}

@MainActor private final class StandbyRig {
    let fake = HostDisplay(
        id: 1, uuid: UUID().uuidString, name: "Synthetic", bounds: CGRect(x: 0, y: 0, width: 1280, height: 720),
        pixels: CGSize(width: 1280, height: 720))
    let vault = StandbyVault()
    let transports = NSHashTable<StandbyTransport>.weakObjects()
    let controllers = NSHashTable<NSWindowController>.weakObjects()
    let windows = NSHashTable<NSWindow>.weakObjects()
    let views = NSHashTable<NSView>.weakObjects()
    var present = true
    var confirmations = 0
    var starts = 0
    var worst: UInt64 = 0

    func makeHost(_ storage: HostStore) -> HostCoordinator {
        let environment = HostEnvironment(
            displays: { [unowned self] in present ? [fake] : [] }, screenAccess: { true }, inputAccess: { true },
            authenticate: { [unowned self] in confirmations += 1 },
            authenticateText: { throw HostIssue.interrupted },
            connect: { [unowned self] _, _ in
                let item = StandbyTransport()
                transports.add(item)
                starts += 1
                return item
            }, capture: { exit(4) }, input: { exit(5) })
        return HostCoordinator(storage: storage, environment: environment)
    }

    func waitUntilRegistered(_ host: HostCoordinator) async throws {
        for _ in 0..<500 {
            if host.registered && host.running && host.active == nil && host.session == nil && host.file == nil {
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw HostIssue.interrupted
    }

    func probe(_ host: HostCoordinator) throws {
        let settings = try HostWindowController(host: host, login: StandbyLogin())
        let inspector = HostReadinessPanel()
        defer {
            settings.close()
            inspector.close()
        }
        let snapshot = settings.readiness()
        guard snapshot.canAccept && !snapshot.canRestoreOnLogin else { throw HostIssue.invalidIdentity }
        inspector.readHistory = { [weak host] in host?.history ?? HostHistory() }
        inspector.render(snapshot)
        inspector.switchHistory()
        inspector.switchHistory()
        for ui: NSWindowController in [settings, inspector] {
            guard let panel = ui.window, let root = panel.contentView, !panel.isVisible else {
                throw HostIssue.interrupted
            }
            root.layoutSubtreeIfNeeded()
            controllers.add(ui)
            windows.add(panel)
            views.add(root)
        }
    }
    func sample(_ round: Int) {
        if case .observed(let size) = MemoryReading.current {
            worst = max(worst, size)
            print(
                String(
                    format: "standby cycles=%d footprint=%.2f MiB sampledPeak=%.2f MiB", round,
                    Double(size) / 1_048_576, Double(worst) / 1_048_576))
            fflush(nil)
        }
    }
    // Start an independent copy of this test runner in the private directory.
    // It attempts just the user's local directory lock and exits immediately.
    private func checkOwnership(_ folder: URL, available: Bool) throws {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        probe.currentDirectoryURL = folder
        probe.environment = [:]
        probe.arguments = [available ? "probe-free" : "probe-held"]
        try probe.run()
        probe.waitUntilExit()
        guard probe.terminationReason == .exit && probe.terminationStatus == 0 else { throw HostIssue.interrupted }
    }

    func run(_ n: Int) async throws {
        guard (1...10000).contains(n) else { throw HostIssue.invalidIdentity }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = HostStore(
            store: SettingsStore(file: folder.appendingPathComponent("settings.json")), secrets: vault)
        var settings = try ClientSettings.defaults()
        settings.logLevel = .debug
        settings.server = .init(
            idServer: "standby.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        try storage.store.save(settings)
        let host = makeHost(storage)
        defer { host.stop() }
        var record = try HostRecord.create(for: settings)
        let password = HostPassword.generate()
        try record.configure(mode: .unattended, secret: password, confirmation: password)
        record.options.resume = true
        record.options.input = true
        try await host.enable(record: record, settings: settings)
        try await waitUntilRegistered(host)
        try checkOwnership(folder, available: false)
        sample(0)
        for round in 1...n {
            if round.isMultiple(of: 4) {
                host.shutdown()
                vault.locked = true
                try host.restore()
                guard !host.running, host.enabled else { throw HostIssue.interrupted }
                vault.locked = false
            } else {
                host.suspend()
            }
            if round == 1 { try checkOwnership(folder, available: false) }
            if round.isMultiple(of: 3) {
                present = false
                try host.wake()
                guard !host.running, host.waitingForDisplay else { throw HostIssue.interrupted }
                present = true
            }
            try host.wake()
            try await waitUntilRegistered(host)
            try autoreleasepool {
                try probe(host)
                host.checkNow()
                CATransaction.flush()
            }
            if round.isMultiple(of: 10) { try await Task.sleep(for: .milliseconds(15)) }
            if round == 1 || round.isMultiple(of: 100) || round == n { sample(round) }
        }
        host.stop()
        try checkOwnership(folder, available: true)
        print("Independent ownership checks OK: standby, paused, released")
        try host.wake()
        try host.restore()
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(20))
            if transports.allObjects.isEmpty && controllers.allObjects.isEmpty && windows.allObjects.isEmpty
                && views.allObjects.isEmpty
            {
                break
            }
        }
        let retained = [
            transports.allObjects.count, controllers.allObjects.count, windows.allObjects.count,
            views.allObjects.count
        ]
        print("Standby remaining transports, controllers, windows, roots: \(retained)")
        sample(-1)
        guard !host.enabled, starts == n + 1, confirmations == 1, vault.interactive == 0,
            retained.allSatisfy({ $0 == 0 })
        else { throw HostIssue.interrupted }
        print(
            "Standby smoke OK: \(n) restore cycles, no real connection, capture, input, login, or Keychain access")
    }
}

@main struct StandbySmoke {
    @MainActor static func main() async {
        if let role = CommandLine.arguments.dropFirst().first, role == "probe-free" || role == "probe-held" {
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
            do {
                let probe = try HostOwnership(store)
                exit(role == "probe-free" && probe.isCurrent ? 0 : 2)
            } catch HostIssue.anotherHost { exit(role == "probe-held" ? 0 : 3) } catch { exit(4) }
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        do { try await StandbyRig().run(Int(CommandLine.arguments.dropFirst().first ?? "") ?? 100) } catch {
            print("Standby smoke failure: \(error)")
            exit(1)
        }
    }
}
