import Darwin
import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

private struct NoPackageReceipts: PackageReceiptProviding {
    func allPackageIDs() -> [String] { [] }
}

/// User-level runtime: moves into a fake Trash, records stopped processes.
private final class RecordingRuntime: UninstallerRuntimeProviding, @unchecked Sendable {
    let trashDirectory: URL
    var processes: [RunningProcessInfo]
    var terminatedPIDs: [pid_t] = []
    var bootedOutAgents: [String] = []
    var recycled: [String] = []

    init(trashDirectory: URL, processes: [RunningProcessInfo] = []) {
        self.trashDirectory = trashDirectory
        self.processes = processes
    }

    func runningInstances(bundleIdentifier: String) -> [pid_t] { [] }
    func terminateApplication(pid: pid_t, force: Bool) -> Bool { true }
    func bootoutUserAgent(uid: UInt32, plistPath: String) throws {
        bootedOutAgents.append(plistPath)
    }
    func recycleToTrash(url: URL) async throws -> URL? {
        try FileManager.default.createDirectory(at: trashDirectory, withIntermediateDirectories: true)
        let destination = trashDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: destination)
        recycled.append(url.path)
        return destination
    }
    func runningProcesses() -> [RunningProcessInfo] { processes }
    func terminateProcess(pid: pid_t) async -> Bool {
        terminatedPIDs.append(pid)
        return true
    }
}

/// Stands in for root: restores write access on the sources (as root would not need it),
/// then runs the real generated script with `/bin/sh` instead of `osascript`.
private final class SimulatedRootExecutor: PrivilegedExecuting, @unchecked Sendable {
    var batches: [[PrivilegedOperation]] = []

    func execute(
        _ operations: [PrivilegedOperation],
        validator: PrivilegedOperationValidator,
        prompt: String
    ) async throws -> [PrivilegedOperationResult] {
        batches.append(operations)
        var runnable: [(index: Int, operation: PrivilegedOperation)] = []
        var results = [PrivilegedOperationResult?](repeating: nil, count: operations.count)
        for (index, operation) in operations.enumerated() {
            do {
                let valid = try validator.validate(operation)
                if case .moveToTrash(let source, _) = valid {
                    chmod(source, 0o755)
                }
                runnable.append((index, valid))
            } catch {
                results[index] = PrivilegedOperationResult(status: .failed(error.localizedDescription))
            }
        }
        let script = PrivilegedScriptBuilder.build(
            operations: runnable,
            trashDirectory: validator.trashDirectory,
            uid: validator.trashOwnerUID,
            gid: validator.trashOwnerGID
        )
        let output = try runShell(script)
        for (index, result) in PrivilegedScriptBuilder.parse(output: output, expectedIndexes: runnable.map(\.index)) {
            results[index] = result
        }
        return results.map { $0 ?? PrivilegedOperationResult(status: .failed("missing")) }
    }
}

private struct CancellingExecutor: PrivilegedExecuting {
    func execute(
        _ operations: [PrivilegedOperation],
        validator: PrivilegedOperationValidator,
        prompt: String
    ) async throws -> [PrivilegedOperationResult] {
        throw PrivilegedExecutionError.cancelled
    }
}

private func runShell(_ script: String) throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sh")
    process.arguments = ["-c", script]
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = Pipe()
    try process.run()
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

private func makeBase(_ label: String) -> URL {
    URL(filePath: "/tmp").appendingPathComponent("MacCleaner\(label)-\(UUID().uuidString)", isDirectory: true)
}

private func writeFile(_ url: URL, bytes: Int = 2048) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x5A, count: bytes).write(to: url)
}

private func makeBundle(at url: URL, bundleID: String, name: String) throws {
    let macOS = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    let plist: [String: Any] = [
        "CFBundleIdentifier": bundleID,
        "CFBundleName": name,
        "CFBundleExecutable": name,
        "CFBundlePackageType": "APPL"
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: url.appendingPathComponent("Contents/Info.plist"))
    try Data(repeating: 0xAB, count: 4096).write(to: macOS.appendingPathComponent(name))
}

private func writeLaunchPlist(at url: URL, label: String, program: String, useArguments: Bool = false) throws {
    var plist: [String: Any] = ["Label": label]
    if useArguments {
        plist["ProgramArguments"] = [program, "--launchd"]
    } else {
        plist["Program"] = program
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: url)
}

private func restoreWritable(_ base: URL) {
    _ = try? runShell("/bin/chmod -R u+w '\(base.path)' 2>/dev/null")
}

@Suite("Privileged uninstall, background jobs, and vendor discovery")
struct PrivilegedUninstallTests {
    @Test("Bundle size counts framework content listed after symlinks")
    func sizeIncludesContentAfterSymlinks() throws {
        let base = makeBase("Size")
        defer { try? FileManager.default.removeItem(at: base) }
        let framework = base.appendingPathComponent("Demo.app/Contents/Frameworks/Engine.framework", isDirectory: true)
        try writeFile(framework.appendingPathComponent("Versions/A/Engine"), bytes: 1_048_576)
        try FileManager.default.createSymbolicLink(
            atPath: framework.appendingPathComponent("Engine").path,
            withDestinationPath: "Versions/Current/Engine"
        )
        try FileManager.default.createSymbolicLink(
            atPath: framework.appendingPathComponent("Resources").path,
            withDestinationPath: "Versions/Current/Resources"
        )
        try FileManager.default.createSymbolicLink(
            atPath: framework.appendingPathComponent("Versions/Current").path,
            withDestinationPath: "A"
        )

        let size = try SafeFileOps.allocatedSize(atPath: base.appendingPathComponent("Demo.app").path)
        #expect(size >= 1_048_576)
    }

    @Test("Detects items the user cannot rename into the Trash")
    func detectsPrivilegeNeeded() throws {
        let base = makeBase("Probe")
        defer {
            restoreWritable(base)
            try? FileManager.default.removeItem(at: base)
        }
        let open = base.appendingPathComponent("Open.app/Contents/Info.plist")
        let lockedApp = base.appendingPathComponent("Locked.app", isDirectory: true)
        let lockedParent = base.appendingPathComponent("LockedParent", isDirectory: true)
        try writeFile(open)
        try writeFile(lockedApp.appendingPathComponent("Contents/Info.plist"))
        try writeFile(lockedParent.appendingPathComponent("child.plist"))
        chmod(lockedApp.path, 0o555)
        chmod(lockedParent.path, 0o555)

        #expect(SafeFileOps.requiresPrivilegeToMove(atPath: base.appendingPathComponent("Open.app").path) == false)
        // A directory needs write access on itself to change parent (its ".." entry).
        #expect(SafeFileOps.requiresPrivilegeToMove(atPath: lockedApp.path) == true)
        #expect(SafeFileOps.requiresPrivilegeToMove(atPath: lockedParent.appendingPathComponent("child.plist").path) == true)
        #expect(SafeFileOps.requiresPrivilegeToMove(atPath: base.appendingPathComponent("missing").path) == false)
    }

    @Test("Generated root script quotes paths, moves into the Trash, and reports each step")
    func scriptRunsAndReports() throws {
        let base = makeBase("Script")
        defer { try? FileManager.default.removeItem(at: base) }
        let trash = base.appendingPathComponent("Home/.Trash").path
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Home"), withIntermediateDirectories: true)
        let source = base.appendingPathComponent("Vendor's \"Tool\" $(touch pwned).bundle")
        try writeFile(source.appendingPathComponent("Contents/Info.plist"))

        #expect(PrivilegedScriptBuilder.shellQuote("it's") == "'it'\\''s'")

        let operations: [(index: Int, operation: PrivilegedOperation)] = [
            (0, .forgetPackage(id: "com.example.never.installed")),
            (1, .moveToTrash(source: source.path, destination: "\(trash)/\(source.lastPathComponent)")),
            (2, .terminateProcess(pid: 999_999, executableRoot: source.path)),
            (3, .bootoutDaemon(plistPath: "/Library/LaunchDaemons/com.example.none.plist", label: "com.example.none")),
            (4, .moveToTrash(source: base.appendingPathComponent("gone").path, destination: "\(trash)/gone"))
        ]
        let script = PrivilegedScriptBuilder.build(operations: operations, trashDirectory: trash, uid: getuid(), gid: getgid())
        let output = try runShell(script)
        let results = PrivilegedScriptBuilder.parse(output: output, expectedIndexes: [0, 1, 2, 3, 4])

        #expect(results[1]?.status == .done)
        #expect(FileManager.default.fileExists(atPath: "\(trash)/\(source.lastPathComponent)/Contents/Info.plist"))
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("pwned").path))
        #expect(!FileManager.default.fileExists(atPath: "pwned"))
        if case .notNeeded = results[2]?.status {} else { Issue.record("Expected terminate to be skipped: \(String(describing: results[2]))") }
        if case .notNeeded = results[3]?.status {} else { Issue.record("Expected bootout to be skipped: \(String(describing: results[3]))") }
        if case .notNeeded = results[4]?.status {} else { Issue.record("Expected missing item to be skipped: \(String(describing: results[4]))") }
        // pkgutil --forget needs root, so as a normal user it reports a failure.
        if case .failed = results[0]?.status {} else { Issue.record("Expected forget to fail without root") }
    }

    @Test("Validator rejects unsafe privileged operations")
    func validatorRejectsUnsafeOperations() throws {
        let base = makeBase("Validator")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let appsDir = home.appendingPathComponent("Applications", isDirectory: true)
        let app = appsDir.appendingPathComponent("Tool.app")
        try makeBundle(at: app, bundleID: "com.vendor.Tool", name: "Tool")
        let policy = PathPolicy(homeDirectory: home.path)
        let validator = PrivilegedOperationValidator(
            homeDirectory: home.path,
            applicationRoots: [appsDir.path],
            leftoverRoots: policy.userAllowedUninstallerRoots
        )

        #expect(throws: (any Error).self) {
            try validator.validate(.moveToTrash(source: app.path, destination: "/etc/Tool.app"))
        }
        #expect(throws: (any Error).self) {
            try validator.validate(.moveToTrash(source: "/System/Applications/Mail.app", destination: "\(home.path)/.Trash/Mail.app"))
        }
        #expect(throws: (any Error).self) {
            try validator.validate(.moveToTrash(source: "\(app.path)/Contents/Info.plist", destination: "\(home.path)/.Trash/Info.plist"))
        }
        #expect(throws: (any Error).self) {
            try validator.validate(.bootoutDaemon(plistPath: "/Library/LaunchDaemons/x.plist", label: "x; rm -rf /"))
        }
        #expect(throws: (any Error).self) {
            try validator.validate(.terminateProcess(pid: 1, executableRoot: app.path))
        }
        #expect(throws: (any Error).self) {
            try validator.validate(.forgetPackage(id: "-rf"))
        }
        let valid = try validator.validate(.moveToTrash(source: app.path, destination: "\(home.path)/.Trash/Tool.app"))
        #expect(valid == .moveToTrash(source: app.path, destination: "\(home.path)/.Trash/Tool.app"))
    }

    @Test("Root-owned app goes through one privileged batch; user items and processes are handled too")
    func rootOwnedAppUsesOneBatch() async throws {
        let base = makeBase("RootApp")
        defer {
            restoreWritable(base)
            try? FileManager.default.removeItem(at: base)
        }
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let appsDir = home.appendingPathComponent("Applications", isDirectory: true)
        let appURL = appsDir.appendingPathComponent("Locked.app")
        try makeBundle(at: appURL, bundleID: "com.vendor.Locked", name: "Locked")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".Trash"), withIntermediateDirectories: true)
        let cache = home.appendingPathComponent("Library/Caches/com.vendor.Locked/data.bin")
        try writeFile(cache)
        chmod(appURL.path, 0o555) // like root:admin 755 for a non-root user

        let discovered = await AppInventory(applicationRoots: [appsDir.path], useSpotlight: false).discoverApplications()
        let app = try #require(discovered.first)
        #expect(app.requiresAdminToRemove)
        let leftovers = LeftoverFinder(homeDirectory: home.path, packageReceiptProvider: NoPackageReceipts())
            .findLeftovers(for: app, allInstalledApps: discovered)
        #expect(leftovers.contains { $0.path.hasSuffix("Caches/com.vendor.Locked") && $0.isSelected })

        let helperPath = appURL.appendingPathComponent("Contents/MacOS/Locked").path
        let runtime = RecordingRuntime(
            trashDirectory: base.appendingPathComponent("UserTrash"),
            processes: [
                RunningProcessInfo(pid: 999_998, uid: getuid(), executablePath: helperPath),
                RunningProcessInfo(pid: 999_997, uid: 0, executablePath: helperPath),
                RunningProcessInfo(pid: 999_996, uid: getuid(), executablePath: "/Applications/Other.app/Contents/MacOS/Other")
            ]
        )
        let executor = SimulatedRootExecutor()

        let report = try await UninstallerService().uninstall(
            plans: [UninstallSelectionPlan(app: app, leftovers: leftovers)],
            homeDirectory: home.path,
            allowedApplicationRoots: [appsDir.path],
            systemLeftoverRoots: [],
            dryRun: false,
            logsDirectory: base.appendingPathComponent("Logs"),
            runtime: runtime,
            privilegedExecutor: executor
        )

        #expect(executor.batches.count == 1)
        let batch = try #require(executor.batches.first)
        #expect(batch.contains { if case .terminateProcess(999_997, _) = $0 { return true }; return false })
        #expect(batch.contains { if case .moveToTrash(let source, _) = $0 { return source.hasSuffix("/Locked.app") }; return false })
        #expect(runtime.terminatedPIDs == [999_998])
        #expect(runtime.recycled.contains { $0.hasSuffix("Caches/com.vendor.Locked") })
        #expect(!FileManager.default.fileExists(atPath: appURL.path))
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".Trash/Locked.app").path))
        #expect(report.failedItems.isEmpty)
        #expect(report.uninstalledApps.map(\.id) == [app.id])
        #expect(report.movedItemCount == 2)
        #expect(report.stoppedCount == 1) // the root PID was not running, so only the user PID counts
        #expect(report.totalBytesMoved >= app.bundleSizeBytes)
    }

    @Test("Cancelled authorization fails only the root-owned items; user items still move")
    func cancelledAuthorizationDoesNotBlockUserItems() async throws {
        let base = makeBase("Cancel")
        defer {
            restoreWritable(base)
            try? FileManager.default.removeItem(at: base)
        }
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let appsDir = home.appendingPathComponent("Applications", isDirectory: true)
        let appURL = appsDir.appendingPathComponent("Locked.app")
        try makeBundle(at: appURL, bundleID: "com.vendor.Locked", name: "Locked")
        let prefs = home.appendingPathComponent("Library/Preferences/com.vendor.Locked.plist")
        try writeFile(prefs)
        chmod(appURL.path, 0o555)

        let discovered = await AppInventory(applicationRoots: [appsDir.path], useSpotlight: false).discoverApplications()
        let app = try #require(discovered.first)
        let leftovers = LeftoverFinder(homeDirectory: home.path, packageReceiptProvider: NoPackageReceipts())
            .findLeftovers(for: app, allInstalledApps: discovered)

        let runtime = RecordingRuntime(trashDirectory: base.appendingPathComponent("UserTrash"))
        let report = try await UninstallerService().uninstall(
            plans: [UninstallSelectionPlan(app: app, leftovers: leftovers)],
            homeDirectory: home.path,
            allowedApplicationRoots: [appsDir.path],
            systemLeftoverRoots: [],
            dryRun: false,
            logsDirectory: base.appendingPathComponent("Logs"),
            runtime: runtime,
            privilegedExecutor: CancellingExecutor()
        )

        #expect(FileManager.default.fileExists(atPath: appURL.path))
        #expect(!FileManager.default.fileExists(atPath: prefs.path))
        #expect(report.uninstalledApps.isEmpty)
        #expect(report.appsStillInstalled.count == 1)
        #expect(report.appsStillInstalled.first?.status == .failed(reason: "Administrator authorization was cancelled."))
        #expect(report.movedItemCount == 1)
        #expect(report.isPartialSuccess)
    }

    @Test("Normalizes vendor names and derives the vendor token")
    func vendorNaming() {
        #expect(LeftoverFinder.normalizedName("Logi Options+ Driver Installer.bundle") == "logioptionsplusdriverinstaller")
        #expect(LeftoverFinder.normalizedName("Logitech.localized") == "logitech")
        #expect(LeftoverFinder.vendorToken(bundleID: "com.logi.optionsplus") == "logi")
        #expect(LeftoverFinder.vendorToken(bundleID: "io.github.someone.tool") == nil)
        #expect(LeftoverFinder.vendorToken(bundleID: "com.lg.app") == nil)
    }

    @Test("Finds vendor files stored under other names through launchd programs, vendor folders, and companions")
    func findsLogiStyleVendorFiles() throws {
        let base = makeBase("Vendor")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let sysLib = base.appendingPathComponent("SysLib", isDirectory: true)
        let shared = base.appendingPathComponent("Shared", isDirectory: true)
        let appsDir = base.appendingPathComponent("Applications", isDirectory: true)
        let utilities = appsDir.appendingPathComponent("Utilities", isDirectory: true)
        let sysSupport = sysLib.appendingPathComponent("Application Support", isDirectory: true)
        let userSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)

        let appURL = appsDir.appendingPathComponent("logioptionsplus.app")
        try makeBundle(at: appURL, bundleID: "com.logi.optionsplus", name: "logioptionsplus")
        let app = InstalledApp(
            name: "logioptionsplus",
            bundleFilename: "logioptionsplus",
            bundleIdentifier: "com.logi.optionsplus",
            version: "2.9",
            bundleURL: appURL,
            bundleSizeBytes: 4096,
            lastUsedDate: nil,
            isAppStoreApp: false,
            teamIdentifier: nil
        )

        let agentProduct = sysSupport.appendingPathComponent("Logitech.localized/LogiOptionsPlus")
        let agentBinary = agentProduct.appendingPathComponent("logioptionsplus_agent.app/Contents/MacOS/logioptionsplus_agent")
        let updaterBinary = agentProduct.appendingPathComponent(
            "logioptionsplus_agent.app/Contents/Frameworks/logioptionsplus_updater.app/Contents/MacOS/logioptionsplus_updater"
        )
        let rightSightDir = sysSupport.appendingPathComponent("Logitech.localized/LogiRightSightForWebcams")
        let rightSightBinary = rightSightDir.appendingPathComponent("LogiRightSight.app/Contents/MacOS/LogiRightSight")
        try writeFile(agentBinary)
        try writeFile(updaterBinary)
        try writeFile(rightSightBinary)
        try writeLaunchPlist(
            at: sysLib.appendingPathComponent("LaunchAgents/com.logi.optionsplus.plist"),
            label: "com.logi.cp-dev-mgr",
            program: agentBinary.path
        )
        try writeLaunchPlist(
            at: sysLib.appendingPathComponent("LaunchDaemons/com.logi.optionsplus.updater.plist"),
            label: "com.logi.optionsplus.updater",
            program: updaterBinary.path,
            useArguments: true
        )
        try writeLaunchPlist(
            at: sysLib.appendingPathComponent("LaunchAgents/com.logitech.LogiRightSight.Agent.plist"),
            label: "com.logitech.LogiRightSight.Agent",
            program: rightSightBinary.path,
            useArguments: true
        )
        try writeFile(sysSupport.appendingPathComponent("Logi/LogiOptionsPlus/settings.json"))
        try writeFile(sysSupport.appendingPathComponent("Logi/LogiPluginService/state.db"))
        try writeFile(sysSupport.appendingPathComponent("Logi/machine_identifier_op"))
        try writeFile(shared.appendingPathComponent("logi/machine_identifier_op"))
        try writeFile(userSupport.appendingPathComponent("Logi/LogiPluginService/cache.db"))
        try makeBundle(at: utilities.appendingPathComponent("LogiPluginService.app"), bundleID: "com.logi.pluginservice", name: "LogiPluginService")
        // A plain wrapper folder around the signed installer app, as Logitech ships it.
        try makeBundle(
            at: utilities.appendingPathComponent("Logi Options+ Driver Installer.bundle/Logi Options+ Driver Installer.app"),
            bundleID: "com.logi.optionsplus.driverinstaller",
            name: "DriverInstaller"
        )
        // Traps: share the "logi" prefix but carry no evidence, or belong to another vendor.
        try writeFile(userSupport.appendingPathComponent("LoginItemsCache/items.db"))
        try writeFile(sysSupport.appendingPathComponent("Logical/data"))
        try makeBundle(at: utilities.appendingPathComponent("LogicTool.app"), bundleID: "com.othervendor.logictool", name: "LogicTool")

        let finder = LeftoverFinder(
            homeDirectory: home.path,
            systemLibraryDirectory: sysLib.path,
            packageReceiptProvider: NoPackageReceipts(),
            applicationDirectories: [appsDir.path, utilities.path],
            sharedDirectories: [shared.path]
        )
        let items = finder.findLeftovers(for: app, allInstalledApps: [app])
        func item(_ url: URL) -> LeftoverItem? {
            items.first { $0.path == PathPolicy.cleanLexicalPath(url.path) }
        }

        let agentPlist = try #require(item(sysLib.appendingPathComponent("LaunchAgents/com.logi.optionsplus.plist")))
        #expect(agentPlist.confidence == .high && agentPlist.requiresHelper)
        #expect(item(sysLib.appendingPathComponent("LaunchDaemons/com.logi.optionsplus.updater.plist"))?.confidence == .high)

        let product = try #require(item(agentProduct))
        #expect(product.confidence == .high && product.isSelected && product.requiresHelper)
        #expect(item(sysSupport.appendingPathComponent("Logi/LogiOptionsPlus"))?.confidence == .high)
        #expect(item(utilities.appendingPathComponent("Logi Options+ Driver Installer.bundle"))?.confidence == .high)

        let lowExpected = [
            rightSightDir,
            sysSupport.appendingPathComponent("Logi/LogiPluginService"),
            sysSupport.appendingPathComponent("Logi/machine_identifier_op"),
            shared.appendingPathComponent("logi"),
            userSupport.appendingPathComponent("Logi"),
            utilities.appendingPathComponent("LogiPluginService.app"),
            sysLib.appendingPathComponent("LaunchAgents/com.logitech.LogiRightSight.Agent.plist")
        ]
        for url in lowExpected {
            let found = item(url)
            #expect(found?.confidence == .low, "\(url.path)")
            #expect(found?.isSelected == false, "\(url.path)")
        }

        #expect(!items.contains { $0.path.contains("LoginItemsCache") || $0.path.contains("Logical") || $0.path.contains("LogicTool") })
        #expect(!items.contains { $0.path.contains("logioptionsplus_agent.app") })
        #expect(Set(items.map { $0.path.lowercased() }).count == items.count)
    }
}
