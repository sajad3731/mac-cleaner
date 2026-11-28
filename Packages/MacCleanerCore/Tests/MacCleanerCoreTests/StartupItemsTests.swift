import Foundation
@testable import MacCleanerCore
import MacCleanerShared
import Testing

private final class StubLaunchctl: LaunchctlRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var loadedTargets: Set<String>
    var runningTargets: Set<String> = []
    var disabledOutput: [String: String]
    var failing: Set<String>

    init(loadedTargets: Set<String> = [], disabledOutput: [String: String] = [:], failing: Set<String> = []) {
        self.loadedTargets = loadedTargets
        self.disabledOutput = disabledOutput
        self.failing = failing
    }

    var calls: [[String]] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    func run(_ arguments: [String]) -> LaunchctlResult {
        lock.lock(); _calls.append(arguments); lock.unlock()
        guard let verb = arguments.first else { return LaunchctlResult(status: 1) }
        if failing.contains(verb) { return LaunchctlResult(status: 5, error: "Input/output error") }
        switch verb {
        case "print-disabled":
            return LaunchctlResult(status: 0, output: disabledOutput[arguments[1]] ?? "")
        case "print":
            guard loadedTargets.contains(arguments[1]) else { return LaunchctlResult(status: 113) }
            return LaunchctlResult(status: 0, output: runningTargets.contains(arguments[1]) ? "\tstate = running\n" : "\tstate = not running\n")
        default:
            return LaunchctlResult(status: 0)
        }
    }
}

private final class StubAdminRunner: AdministratorScriptRunning, @unchecked Sendable {
    var scripts: [String] = []
    var output = ""

    func run(script: String, prompt: String) throws -> String {
        scripts.append(script)
        return output
    }
}

private final class StubRuntime: UninstallerRuntimeProviding, @unchecked Sendable {
    let trash: URL
    var bootedOut: [String] = []
    var recycled: [String] = []

    init(trash: URL) { self.trash = trash }

    func runningInstances(bundleIdentifier: String) -> [pid_t] { [] }
    func terminateApplication(pid: pid_t, force: Bool) -> Bool { true }
    func bootoutUserAgent(uid: UInt32, plistPath: String) throws { bootedOut.append(plistPath) }
    func recycleToTrash(url: URL) async throws -> URL? {
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let destination = trash.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: destination)
        recycled.append(url.path)
        return destination
    }
}

private struct UnusedPrivilegedExecutor: PrivilegedExecuting {
    func execute(_ operations: [PrivilegedOperation], validator: PrivilegedOperationValidator, prompt: String) async throws -> [PrivilegedOperationResult] {
        Issue.record("No privileged operation expected")
        return operations.map { _ in PrivilegedOperationResult(status: .failed("unexpected")) }
    }
}

private struct StubLoginItems: LoginItemsProviding {
    let items: [LoginItem]
    let removeError: StartupItemError?

    func list() throws -> [LoginItem] { items }
    func remove(_ item: LoginItem) throws {
        if let removeError { throw removeError }
    }
}

@Suite("Login Items and Background Items")
struct StartupItemsTests {
    private func makeTempDir() throws -> URL {
        // /private/tmp: the per-user temp folder is on the path policy's deny list.
        let url = URL(filePath: "/private/tmp")
            .appendingPathComponent("MacCleanerStartupTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writePlist(_ dict: [String: Any], to path: String) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: URL(filePath: path))
    }

    // MARK: - Parsing

    @Test func parsesDisabledOverrides() {
        let output = """
        disabled services = {
            "local.pacserver" => enabled
            "com.example.agent" => disabled
            "com.old.style" => true
            "com.old.on" => false
        }
        login item associations = {
        }
        """
        let parsed = BackgroundItemScanner.parseDisabledOverrides(output)
        #expect(parsed == ["local.pacserver": false, "com.example.agent": true, "com.old.style": true, "com.old.on": false])
    }

    @Test func findsOutermostAppBundleAndVendorName() {
        #expect(BackgroundItemScanner.enclosingAppBundle(of: "/Applications/Foo.app/Contents/Library/Helper.app/Contents/MacOS/h") == "/Applications/Foo.app")
        #expect(BackgroundItemScanner.enclosingAppBundle(of: "/Library/PrivilegedHelperTools/com.foo.helper") == nil)
        #expect(BackgroundItemScanner.vendorName(fromLabel: "com.google.GoogleUpdater.wake") == "Google")
        #expect(BackgroundItemScanner.vendorName(fromLabel: "io.github.clash-verge-rev.service") == "Clash-verge-rev")
    }

    // MARK: - Scanner

    @Test func scannerReadsStateAndSkipsAppleJobs() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let user = root.appendingPathComponent("UserAgents").path
        let system = root.appendingPathComponent("SystemAgents").path
        let daemons = root.appendingPathComponent("Daemons").path
        for dir in [user, system, daemons] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        let appBundle = root.appendingPathComponent("Foo.app").path
        let program = "\(appBundle)/Contents/MacOS/FooAgent"
        try FileManager.default.createDirectory(atPath: (program as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: program, contents: Data())

        try writePlist(["Label": "com.foo.agent", "ProgramArguments": [program], "RunAtLoad": true], to: "\(user)/com.foo.agent.plist")
        try writePlist(["Label": "com.gone.agent", "Program": "/nonexistent/gone"], to: "\(user)/com.gone.agent.plist")
        try writePlist(["Label": "com.apple.something", "Program": "/usr/bin/true"], to: "\(user)/com.apple.something.plist")
        try writePlist(["Label": "com.bar.agent", "Program": "/usr/bin/true", "Disabled": true, "AssociatedBundleIdentifiers": "com.bar.app"], to: "\(system)/com.bar.agent.plist")
        try writePlist(["Label": "com.baz.daemon", "Program": "/usr/bin/true", "KeepAlive": ["SuccessfulExit": false]], to: "\(daemons)/com.baz.daemon.plist")
        try Data("not a plist".utf8).write(to: URL(filePath: "\(daemons)/broken.plist"))

        let launchctl = StubLaunchctl(
            loadedTargets: ["gui/501/com.foo.agent", "system/com.baz.daemon"],
            disabledOutput: [
                "gui/501": "\"com.foo.agent\" => enabled\n\"com.gone.agent\" => disabled",
                "system": "\"com.baz.daemon\" => enabled"
            ]
        )
        launchctl.runningTargets = ["gui/501/com.foo.agent"]
        let scanner = BackgroundItemScanner(
            roots: .init(userAgents: user, systemAgents: system, daemons: daemons),
            uid: 501,
            launchctl: launchctl,
            appPathForBundleID: { $0 == "com.bar.app" ? "/Applications/Bar.app" : nil }
        )
        let items = Dictionary(uniqueKeysWithValues: scanner.scan().map { ($0.label, $0) })

        #expect(items.keys.sorted() == ["com.bar.agent", "com.baz.daemon", "com.foo.agent", "com.gone.agent"])

        let foo = try #require(items["com.foo.agent"])
        #expect(foo.kind == .userAgent)
        #expect(foo.ownerName == "Foo")
        #expect(foo.ownerAppPath == appBundle)
        #expect(foo.isEnabled && foo.isLoaded && foo.isRunning && foo.runsAtLoad && !foo.isProgramMissing)

        let gone = try #require(items["com.gone.agent"])
        #expect(!gone.isEnabled && !gone.isLoaded && gone.isProgramMissing)

        let bar = try #require(items["com.bar.agent"])
        #expect(bar.kind == .systemAgent && !bar.isEnabled && bar.ownerName == "Bar")

        let baz = try #require(items["com.baz.daemon"])
        #expect(baz.kind == .daemon && baz.isLoaded && !baz.isRunning && baz.keepsAlive && baz.needsAdminToToggle)
        #expect(baz.serviceTarget(uid: 501) == "system/com.baz.daemon")
    }

    // MARK: - Enable / disable

    private func item(kind: BackgroundItem.Kind, label: String, plistPath: String, loaded: Bool, enabled: Bool = true) -> BackgroundItem {
        BackgroundItem(
            kind: kind, plistPath: plistPath, label: label, programPath: nil, ownerName: "Test",
            ownerAppPath: nil, runsAtLoad: true, keepsAlive: false, isEnabled: enabled, isLoaded: loaded,
            isProgramMissing: false, needsAdminToRemove: false
        )
    }

    @Test func disablingUserAgentWritesOverrideThenBootsOut() async throws {
        let logs = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: logs) }
        let launchctl = StubLaunchctl(loadedTargets: ["gui/501/com.foo.agent"])
        let service = BackgroundItemService(
            launchctl: launchctl, adminRunner: StubAdminRunner(), runtime: StubRuntime(trash: logs),
            privilegedExecutor: UnusedPrivilegedExecutor(), uid: 501
        )
        let agent = item(kind: .userAgent, label: "com.foo.agent", plistPath: "/tmp/com.foo.agent.plist", loaded: true)
        try await service.setEnabled(agent, enabled: false, dryRun: false, logsDirectory: logs)

        let verbs = launchctl.calls.filter { $0.first != "print" }
        #expect(verbs == [["disable", "gui/501/com.foo.agent"], ["bootout", "gui/501/com.foo.agent"]])
    }

    @Test func enablingUnloadedAgentBootstrapsIt() async throws {
        let logs = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: logs) }
        let launchctl = StubLaunchctl()
        let service = BackgroundItemService(
            launchctl: launchctl, adminRunner: StubAdminRunner(), runtime: StubRuntime(trash: logs),
            privilegedExecutor: UnusedPrivilegedExecutor(), uid: 501
        )
        let agent = item(kind: .systemAgent, label: "com.bar.agent", plistPath: "/Library/LaunchAgents/com.bar.agent.plist", loaded: false, enabled: false)
        try await service.setEnabled(agent, enabled: true, dryRun: false, logsDirectory: logs)

        let verbs = launchctl.calls.filter { $0.first != "print" }
        #expect(verbs == [["enable", "gui/501/com.bar.agent"], ["bootstrap", "gui/501", "/Library/LaunchAgents/com.bar.agent.plist"]])
    }

    @Test func bootstrapFailureIsReported() async throws {
        let logs = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: logs) }
        let service = BackgroundItemService(
            launchctl: StubLaunchctl(failing: ["bootstrap"]), adminRunner: StubAdminRunner(),
            runtime: StubRuntime(trash: logs), privilegedExecutor: UnusedPrivilegedExecutor(), uid: 501
        )
        let agent = item(kind: .userAgent, label: "com.foo.agent", plistPath: "/tmp/com.foo.agent.plist", loaded: false, enabled: false)
        await #expect(throws: StartupItemError.self) {
            try await service.setEnabled(agent, enabled: true, dryRun: false, logsDirectory: logs)
        }
    }

    @Test func dryRunTogglesNothing() async throws {
        let logs = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: logs) }
        let launchctl = StubLaunchctl()
        let admin = StubAdminRunner()
        let service = BackgroundItemService(
            launchctl: launchctl, adminRunner: admin, runtime: StubRuntime(trash: logs),
            privilegedExecutor: UnusedPrivilegedExecutor(), uid: 501
        )
        try await service.setEnabled(item(kind: .userAgent, label: "com.a", plistPath: "/tmp/a.plist", loaded: true), enabled: false, dryRun: true, logsDirectory: logs)
        try await service.setEnabled(item(kind: .daemon, label: "com.d", plistPath: "/Library/LaunchDaemons/com.d.plist", loaded: true), enabled: false, dryRun: true, logsDirectory: logs)
        #expect(launchctl.calls.isEmpty)
        #expect(admin.scripts.isEmpty)
    }

    @Test func daemonToggleRunsOneQuotedAdminScript() async throws {
        let logs = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: logs) }
        let daemons = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: daemons) }
        let plist = daemons.appendingPathComponent("com.baz.daemon.plist").path
        FileManager.default.createFile(atPath: plist, contents: Data())

        let admin = StubAdminRunner()
        let launchctl = StubLaunchctl()
        let service = BackgroundItemService(
            launchctl: launchctl, adminRunner: admin, runtime: StubRuntime(trash: logs),
            privilegedExecutor: UnusedPrivilegedExecutor(), uid: 501, daemonsRoot: daemons.path
        )
        try await service.setEnabled(item(kind: .daemon, label: "com.baz.daemon", plistPath: plist, loaded: true), enabled: false, dryRun: false, logsDirectory: logs)

        #expect(launchctl.calls.isEmpty)
        let script = try #require(admin.scripts.first)
        #expect(script.contains("/bin/launchctl disable 'system/com.baz.daemon'"))
        #expect(script.contains("/bin/launchctl bootout 'system/com.baz.daemon'"))

        admin.output = "MCFAIL could not disable com.baz.daemon\n"
        await #expect(throws: StartupItemError.launchctlFailed("could not disable com.baz.daemon")) {
            try await service.setEnabled(item(kind: .daemon, label: "com.baz.daemon", plistPath: plist, loaded: true), enabled: false, dryRun: false, logsDirectory: logs)
        }
    }

    @Test func daemonOutsideDaemonsFolderAndBadLabelsAreRejected() async throws {
        let logs = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: logs) }
        let admin = StubAdminRunner()
        let service = BackgroundItemService(
            launchctl: StubLaunchctl(), adminRunner: admin, runtime: StubRuntime(trash: logs),
            privilegedExecutor: UnusedPrivilegedExecutor(), uid: 501, daemonsRoot: "/Library/LaunchDaemons"
        )
        await #expect(throws: StartupItemError.self) {
            try await service.setEnabled(self.item(kind: .daemon, label: "com.x", plistPath: "/tmp/com.x.plist", loaded: true), enabled: false, dryRun: false, logsDirectory: logs)
        }
        await #expect(throws: PrivilegedOperationValidationError.self) {
            try await service.setEnabled(self.item(kind: .daemon, label: "x'; rm -rf /", plistPath: "/Library/LaunchDaemons/x.plist", loaded: true), enabled: false, dryRun: false, logsDirectory: logs)
        }
        #expect(admin.scripts.isEmpty)
    }

    // MARK: - Remove

    @Test func removingUserAgentBootsOutAndTrashesPlist() async throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let agents = home.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let plist = agents.appendingPathComponent("com.foo.agent.plist").path
        try writePlist(["Label": "com.foo.agent", "Program": "/usr/bin/true"], to: plist)

        let runtime = StubRuntime(trash: home.appendingPathComponent(".Trash"))
        let service = BackgroundItemService(
            launchctl: StubLaunchctl(), adminRunner: StubAdminRunner(), runtime: runtime,
            privilegedExecutor: UnusedPrivilegedExecutor(), homeDirectory: home.path, uid: getuid()
        )
        let agent = item(kind: .userAgent, label: "com.foo.agent", plistPath: plist, loaded: true)
        let report = try await service.remove([agent], dryRun: false, logsDirectory: home.appendingPathComponent("logs"))

        #expect(report.failures.isEmpty)
        #expect(report.removedIDs == [plist])
        #expect(runtime.bootedOut == [plist])
        #expect(runtime.recycled == [plist])
        #expect(!FileManager.default.fileExists(atPath: plist))
    }

    @Test func removeRejectsPathsOutsideAllowedRootsAndDryRunKeepsFiles() async throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let agents = home.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let plist = agents.appendingPathComponent("com.keep.plist").path
        try writePlist(["Label": "com.keep"], to: plist)

        let runtime = StubRuntime(trash: home.appendingPathComponent(".Trash"))
        let service = BackgroundItemService(
            launchctl: StubLaunchctl(), adminRunner: StubAdminRunner(), runtime: runtime,
            privilegedExecutor: UnusedPrivilegedExecutor(), homeDirectory: home.path, uid: getuid()
        )
        let outside = item(kind: .userAgent, label: "com.outside", plistPath: "/etc/hosts", loaded: false)
        let inside = item(kind: .userAgent, label: "com.keep", plistPath: plist, loaded: false)
        let report = try await service.remove([outside, inside], dryRun: true, logsDirectory: home.appendingPathComponent("logs"))

        #expect(report.failures.map(\.path) == ["/etc/hosts"])
        #expect(report.removedIDs == [plist])
        #expect(runtime.recycled.isEmpty && runtime.bootedOut.isEmpty)
        #expect(FileManager.default.fileExists(atPath: plist))
    }

    // MARK: - Login items

    @Test func parsesSystemEventsOutput() {
        let fs = SystemEventsLoginItems.fieldSeparator
        let rs = SystemEventsLoginItems.recordSeparator
        let output = "Flux\(fs)/Applications/Flux.app\(fs)false\(rs)Gone, Inc\(fs)/Applications/Gone.app\(fs)true\(rs)Flux\(fs)/Applications/Flux.app\(fs)false\(rs)\n"
        let items = SystemEventsLoginItems.parse(output, fileExists: { $0 == "/Applications/Flux.app" })
        #expect(items.count == 2)
        #expect(items[0] == LoginItem(name: "Flux", path: "/Applications/Flux.app", isHidden: false, exists: true))
        #expect(items[1] == LoginItem(name: "Gone, Inc", path: "/Applications/Gone.app", isHidden: true, exists: false))
    }

    @Test func loginItemRemovalStopsAtAutomationDenial() async throws {
        let logs = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: logs) }
        let items = [
            LoginItem(name: "A", path: "/Applications/A.app", isHidden: false, exists: true),
            LoginItem(name: "B", path: "/Applications/B.app", isHidden: false, exists: true)
        ]
        let denied = LoginItemsService(provider: StubLoginItems(items: items, removeError: .automationDenied))
        let report = try await denied.remove(items, dryRun: false, logsDirectory: logs)
        #expect(report.removedIDs.isEmpty)
        #expect(report.failures.map(\.name) == ["A", "B"])

        let ok = LoginItemsService(provider: StubLoginItems(items: items, removeError: nil))
        let okReport = try await ok.remove(items, dryRun: false, logsDirectory: logs)
        #expect(okReport.removedIDs == items.map(\.id))
        #expect(okReport.failures.isEmpty)
    }
}
