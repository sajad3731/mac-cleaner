import Darwin
import Foundation
import MacCleanerCore
import MacCleanerShared
import Synchronization
import Testing

// MARK: - Fixture helpers

private func makeTempDirectory(_ label: String) throws -> URL {
    // Real path (/private/tmp): directory listings report resolved paths.
    let url = URL(filePath: "/private/tmp")
        .appendingPathComponent("MacCleaner\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFile(_ url: URL, bytes: Int, modified: Date? = nil) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x5A, count: bytes).write(to: url)
    if let modified {
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
}

private func exists(_ path: String) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0
}

private func defaultSnapshot(
    logDays: Int = 7,
    installerDays: Int = 30,
    exclusions: [ExclusionEntry] = [],
    skipRunning: Bool = true
) -> AppSettingsSnapshot {
    AppSettingsSnapshot(
        showDockIcon: true,
        skipRunningAppCaches: skipRunning,
        logAgeThresholdDays: logDays,
        oldInstallerAgeThresholdDays: installerDays,
        exclusions: exclusions
    )
}

private struct NoDevices: ConnectedDeviceProviding {
    func connectedOSVersions() -> Set<String> { [] }
}

private struct FixedSimctl: SimctlProviding {
    let count: Int
    let bytes: Int64
    let deleteError: (any Error)?

    func findUnavailableSimulators(homeDirectory: String) -> UnavailableSimulatorsSummary {
        UnavailableSimulatorsSummary(count: count, estimatedBytes: bytes)
    }

    func deleteUnavailableSimulators() throws -> Int {
        if let deleteError { throw deleteError }
        return count
    }
}

private struct SimctlBroken: Error, LocalizedError {
    var errorDescription: String? { "simctl is not installed" }
}

private func fixtureEnvironment(
    home: URL,
    darwinCache: URL? = nil,
    now: Date = Date(),
    settings: AppSettingsSnapshot = defaultSnapshot(),
    runningApps: RunningAppSnapshot = RunningAppSnapshot(),
    simctl: any SimctlProviding = FixedSimctl(count: 0, bytes: 0, deleteError: nil),
    zipInspector: @escaping @Sendable (String) -> Bool = { _ in false },
    environmentVariables: [String: String] = [:],
    helperStatus: HelperStatus = .unavailableNoSigningIdentity
) -> CleanupEnvironment {
    CleanupEnvironment(
        homeDirectory: home.path,
        systemLibraryDirectory: home.appendingPathComponent("FakeSystemLibrary").path,
        privateVarLogDirectory: home.appendingPathComponent("FakeVarLog").path,
        darwinUserCacheDirectory: darwinCache?.path,
        scanMountedVolumeTrashes: false,
        now: now,
        settings: settings,
        runningApps: runningApps,
        hasFullDiskAccess: true,
        helperStatus: helperStatus,
        simctlProvider: simctl,
        connectedDeviceProvider: NoDevices(),
        zipInstallerInspector: zipInspector,
        environmentVariables: environmentVariables
    )
}

// MARK: - Process runner

@Suite("Process runner")
struct ProcessRunnerTests {
    @Test("Large output on both pipes does not deadlock and is captured completely")
    func drainsBothPipes() throws {
        // 300 KB on each pipe: far beyond one 64 KB pipe buffer.
        let output = try ProcessRunner.run(
            "/bin/sh",
            arguments: ["-c", "/usr/bin/head -c 300000 /dev/zero | /usr/bin/tr '\\0' 'o'; /usr/bin/head -c 300000 /dev/zero | /usr/bin/tr '\\0' 'e' >&2; exit 3"]
        )
        #expect(output.status == 3)
        #expect(output.standardOutput.count == 300_000)
        #expect(output.standardError.count == 300_000)
        #expect(output.standardOutput.allSatisfy { $0 == UInt8(ascii: "o") })
    }

    @Test("Uncaptured streams go to /dev/null and missing tools throw")
    func uncapturedStreamsAndMissingTool() throws {
        let output = try ProcessRunner.run(
            "/bin/sh",
            arguments: ["-c", "echo out; echo err >&2"],
            captureStandardOutput: false
        )
        #expect(output.status == 0)
        #expect(output.standardOutput.isEmpty)
        #expect(output.standardErrorText == "err")

        #expect(throws: (any Error).self) {
            try ProcessRunner.run("/nonexistent/tool-\(UUID().uuidString)", arguments: [])
        }
    }
}

// MARK: - File operations

@Suite("Safe file operations")
struct SafeFileOpsTests {
    @Test("One walk reports the same size as allocatedSize and the newest nested file date")
    func itemStatsMatchesSeparateWalks() throws {
        let base = try makeTempDirectory("Stats")
        defer { try? FileManager.default.removeItem(at: base) }

        let now = Date()
        let old = now.addingTimeInterval(-40 * 86_400)
        let newest = now.addingTimeInterval(-2 * 86_400)
        let folder = base.appendingPathComponent("folder")
        try writeFile(folder.appendingPathComponent("a.bin"), bytes: 10_000, modified: old)
        try writeFile(folder.appendingPathComponent("deep/b.bin"), bytes: 20_000, modified: newest)
        try writeFile(base.appendingPathComponent("outside/huge.bin"), bytes: 500_000, modified: now)
        // A symlink to a big folder must count neither its size nor its date.
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link"),
            withDestinationURL: base.appendingPathComponent("outside")
        )
        // Folder dates move on every change; the newest *file* is what counts.
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: folder.path)

        let stats = try SafeFileOps.itemStats(atPath: folder.path)
        let size = try SafeFileOps.allocatedSize(atPath: folder.path)
        #expect(stats.allocatedBytes == size)
        #expect(stats.allocatedBytes >= 30_000)
        #expect(stats.allocatedBytes < 500_000)
        let date = try #require(stats.newestModificationDate)
        #expect(abs(date.timeIntervalSince(newest)) < 2)

        let fileStats = try SafeFileOps.itemStats(atPath: folder.appendingPathComponent("a.bin").path)
        #expect(fileStats.allocatedBytes >= 10_000)
        #expect(abs((fileStats.newestModificationDate ?? .distantPast).timeIntervalSince(old)) < 2)

        #expect(throws: (any Error).self) {
            try SafeFileOps.itemStats(atPath: base.appendingPathComponent("missing").path)
        }
    }

    @Test("Clearing a large nested folder removes every entry and counts freed bytes")
    func clearsLargeDirectoryCompletely() throws {
        let home = try makeTempDirectory("Clear")
        defer { try? FileManager.default.removeItem(at: home) }

        let cache = home.appendingPathComponent("Library/Caches/com.example.Big")
        for dir in 0..<20 {
            for file in 0..<150 {
                try writeFile(cache.appendingPathComponent("d\(dir)/f\(file).bin"), bytes: 600)
            }
        }
        try writeFile(cache.appendingPathComponent("top.bin"), bytes: 4096)
        let policy = PathPolicy(homeDirectory: home.path)
        let roots = policy.userAllowedCleanupRoots

        let dryRun = SafeFileOps.deleteSafely(
            path: cache.path,
            contentsOnly: true,
            policy: policy,
            context: .directoryContents(allowedRoots: roots),
            dryRun: true
        )
        #expect(dryRun.count == 1)
        #expect(dryRun.first?.status == .dryRun)
        #expect((dryRun.first?.bytesAffected ?? 0) > 3000 * 600)
        #expect(exists(cache.appendingPathComponent("d0/f0.bin").path))

        let results = SafeFileOps.deleteSafely(
            path: cache.path,
            contentsOnly: true,
            policy: policy,
            context: .directoryContents(allowedRoots: roots),
            dryRun: false
        )
        #expect(results.allSatisfy { $0.status == .deleted })
        #expect((results.first?.bytesAffected ?? 0) > 3000 * 600)
        #expect(exists(cache.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).isEmpty)
    }

    @Test("Whole-item delete removes a folder; contents-only refuses a plain file")
    func deleteModes() throws {
        let home = try makeTempDirectory("DeleteModes")
        defer { try? FileManager.default.removeItem(at: home) }
        let policy = PathPolicy(homeDirectory: home.path)
        let roots = policy.userAllowedCleanupRoots

        let folder = home.appendingPathComponent("Library/Logs/OldTool")
        try writeFile(folder.appendingPathComponent("x/y.log"), bytes: 2048)
        let removed = SafeFileOps.deleteSafely(
            path: folder.path, contentsOnly: false, policy: policy,
            context: .cleanupOrLeftover(allowedRoots: roots), dryRun: false
        )
        #expect(removed.first?.status == .deleted)
        #expect(!exists(folder.path))

        let file = home.appendingPathComponent("Library/Logs/file.log")
        try writeFile(file, bytes: 100)
        let refused = SafeFileOps.deleteSafely(
            path: file.path, contentsOnly: true, policy: policy,
            context: .directoryContents(allowedRoots: roots), dryRun: false
        )
        #expect(refused.first?.status == .skipped)
        #expect(exists(file.path))

        let gone = SafeFileOps.deleteSafely(
            path: home.appendingPathComponent("Library/Logs/missing.log").path, contentsOnly: false,
            policy: policy, context: .cleanupOrLeftover(allowedRoots: roots), dryRun: false
        )
        #expect(gone.first?.reason == "Item no longer exists.")
    }

    @Test("Helper Trash move picks a new name when a dangling symlink holds the original one")
    func helperTrashMoveAvoidsDanglingSymlinkName() throws {
        let base = try makeTempDirectory("TrashName")
        defer { try? FileManager.default.removeItem(at: base) }
        let support = base.appendingPathComponent("Library/Application Support")
        let trash = base.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let source = support.appendingPathComponent("com.vendor.Tool")
        try writeFile(source.appendingPathComponent("data.bin"), bytes: 1024)
        try FileManager.default.createSymbolicLink(
            atPath: trash.appendingPathComponent("com.vendor.Tool").path,
            withDestinationPath: "/nonexistent/target"
        )

        let validator = HelperOperationValidator(cleanupRoots: [], uninstallerRoots: [support.path])
        let result = validator.moveToUserTrash(
            path: source.path,
            uid: getuid(),
            trashDirectoryOverride: trash.path,
            chownEnabled: false,
            dryRun: false
        )
        #expect(result.first?.status == .trashed)
        // "com.vendor.Tool" reads as name "com.vendor" + extension "Tool".
        #expect(result.first?.destinationPath == trash.appendingPathComponent("com.vendor 2.Tool").path)
        #expect(!exists(source.path))
        // The symlink that held the name is left alone.
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: trash.appendingPathComponent("com.vendor.Tool").path)) == "/nonexistent/target")
    }
}

// MARK: - Cleanup scanning and cleaning

@Suite("Cleanup categories end to end")
struct CleanupCategoryCoverageTests {
    @Test("Every user category finds its items on a fake home")
    func everyUserCategory() async throws {
        let base = try makeTempDirectory("AllCategories")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        let darwinCache = base.appendingPathComponent("DarwinCache")
        let now = Date()
        let daysAgo = { (days: Double) in now.addingTimeInterval(-days * 86_400) }

        try writeFile(home.appendingPathComponent("Library/Caches/com.example.App/blob"), bytes: 8192, modified: daysAgo(1))
        try writeFile(home.appendingPathComponent("Library/Logs/OldApp/old.log"), bytes: 4096, modified: daysAgo(30))
        try writeFile(home.appendingPathComponent("Library/Logs/DiagnosticReports/crash.ips"), bytes: 4096, modified: daysAgo(1))
        try writeFile(darwinCache.appendingPathComponent("com.example.Stale/x"), bytes: 4096, modified: daysAgo(10))
        try writeFile(darwinCache.appendingPathComponent("com.example.Fresh/x"), bytes: 4096, modified: daysAgo(1))
        try writeFile(home.appendingPathComponent("Library/Developer/Xcode/DerivedData/App-abc/Build/x.o"), bytes: 8192, modified: daysAgo(5))
        try writeFile(home.appendingPathComponent("Library/Developer/Xcode/Archives/2026-01-01/App.xcarchive/Info.plist"), bytes: 4096)
        try writeFile(home.appendingPathComponent(".npm/_cacache/index/x"), bytes: 4096)
        try writeFile(home.appendingPathComponent("go-cache-custom/aa/bb"), bytes: 4096)
        try writeFile(home.appendingPathComponent("Library/Containers/com.apple.mail/Data/Library/Mail Downloads/abc/file.pdf"), bytes: 4096)
        try writeFile(home.appendingPathComponent("Downloads/Old.dmg"), bytes: 4096, modified: daysAgo(90))
        try writeFile(home.appendingPathComponent("Downloads/New.dmg"), bytes: 4096, modified: daysAgo(1))
        try writeFile(home.appendingPathComponent("Downloads/OldApp.zip"), bytes: 4096, modified: daysAgo(90))
        try writeFile(home.appendingPathComponent("Downloads/Photos.zip"), bytes: 4096, modified: daysAgo(90))
        try writeFile(home.appendingPathComponent(".Trash/Deleted.txt"), bytes: 4096)

        let env = fixtureEnvironment(
            home: home,
            darwinCache: darwinCache,
            now: now,
            simctl: FixedSimctl(count: 2, bytes: 1_000_000, deleteError: nil),
            zipInspector: { $0.hasSuffix("OldApp.zip") },
            environmentVariables: ["GOCACHE": home.appendingPathComponent("go-cache-custom").path]
        )

        let progress = Mutex<[ScanCategoryProgress]>([])
        let results = try await Scanner().scan(environment: env) { update in
            progress.withLock { $0.append(update) }
        }
        #expect(results.map(\.id) == CleanupCategoryID.allCases)
        let updates = progress.withLock { $0 }
        #expect(updates.count == CleanupCategoryID.allCases.count * 2)

        func names(_ id: CleanupCategoryID) -> Set<String> {
            Set(results.first { $0.id == id }?.items.map(\.displayName) ?? [])
        }
        #expect(names(.userCaches) == ["com.example.App"])
        #expect(names(.userLogs) == ["OldApp", "DiagnosticReports/crash.ips"])
        #expect(names(.temporaryCaches) == ["com.example.Stale"])
        #expect(names(.xcodeJunk) == ["DerivedData/App-abc", "Unavailable Simulators (2)"])
        #expect(names(.xcodeArchives) == ["2026-01-01"])
        #expect(names(.developerCaches) == ["npm Cache", "Go Build Cache (GOCACHE)"])
        #expect(names(.mailDownloads) == ["abc"])
        #expect(names(.oldInstallers) == ["Old.dmg", "OldApp.zip"])
        #expect(names(.trash) == ["Deleted.txt"])

        // System categories stay locked without a signed helper.
        for id in [CleanupCategoryID.systemCaches, .systemLogs] {
            let result = try #require(results.first { $0.id == id })
            #expect(result.accessState.isLocked)
            #expect(result.items.isEmpty)
        }
        // Defaults: archives and installers are opt-in.
        #expect(results.first { $0.id == .xcodeArchives }?.items.allSatisfy { !$0.isSelected } == true)
        #expect(results.first { $0.id == .oldInstallers }?.items.allSatisfy { !$0.isSelected } == true)
    }

    @Test("Exclusions by path and bundle ID hide items from every category")
    func exclusionsApply() async throws {
        let home = try makeTempDirectory("Exclusions")
        defer { try? FileManager.default.removeItem(at: home) }
        try writeFile(home.appendingPathComponent("Library/Caches/com.example.Keep/x"), bytes: 4096)
        try writeFile(home.appendingPathComponent("Library/Caches/com.example.Drop/x"), bytes: 4096)
        try writeFile(home.appendingPathComponent(".Trash/Kept Folder/x"), bytes: 4096)

        let env = fixtureEnvironment(
            home: home,
            settings: defaultSnapshot(exclusions: [
                ExclusionEntry(kind: .bundleID, value: "com.example.keep"),
                ExclusionEntry(kind: .path, value: home.appendingPathComponent(".Trash/Kept Folder").path)
            ])
        )
        let results = try await Scanner().scan(categories: [.userCaches, .trash], environment: env)
        #expect(results[0].items.map(\.displayName) == ["com.example.Drop"])
        #expect(results[1].items.isEmpty)
    }

    @Test("A cancelled scan throws CancellationError")
    func cancelledScanThrows() async throws {
        let home = try makeTempDirectory("CancelScan")
        defer { try? FileManager.default.removeItem(at: home) }
        let env = fixtureEnvironment(home: home)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Scanner().scan(environment: env)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("Live clean empties Trash, clears caches, deletes installers, and reports simctl failures")
    func liveCleanAllUserActions() async throws {
        let base = try makeTempDirectory("LiveClean")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        let logs = base.appendingPathComponent("Logs")
        let now = Date()
        try writeFile(home.appendingPathComponent("Library/Caches/com.example.App/a/b.bin"), bytes: 8192)
        try writeFile(home.appendingPathComponent(".Trash/Old Report.pdf"), bytes: 8192)
        try writeFile(home.appendingPathComponent(".Trash/Folder/inner.txt"), bytes: 8192)
        try writeFile(home.appendingPathComponent("Downloads/Setup.pkg"), bytes: 8192, modified: now.addingTimeInterval(-90 * 86_400))

        let env = fixtureEnvironment(
            home: home,
            now: now,
            simctl: FixedSimctl(count: 1, bytes: 4096, deleteError: SimctlBroken())
        )
        var results = try await Scanner().scan(categories: [.userCaches, .trash, .oldInstallers, .xcodeJunk], environment: env)
        for index in results.indices {
            for itemIndex in results[index].items.indices {
                results[index].items[itemIndex].isSelected = true
            }
        }
        let items = results.flatMap(\.items)
        #expect(items.count == 5)

        let report = try await Cleaner().clean(items: items, environment: env, dryRun: false, logsDirectory: logs)
        #expect(!report.isDryRun)
        #expect(report.emptiedTrashCount == 2)
        #expect(report.cleanedCount == 2)
        #expect(report.freedBytes >= 4 * 8192)
        #expect(report.skippedItems.count == 1)
        #expect(report.skippedItems.first?.reason == "simctl is not installed")

        #expect(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".Trash").path).isEmpty)
        #expect(exists(home.appendingPathComponent("Library/Caches/com.example.App").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Library/Caches/com.example.App").path).isEmpty)
        #expect(!exists(home.appendingPathComponent("Downloads/Setup.pkg").path))

        let log = try String(contentsOf: report.logFileURL, encoding: .utf8)
        #expect(log.contains("(LIVE)"))
        #expect(log.contains("TRASH_EMPTY"))
        #expect(log.contains("SKIPPED"))
        #expect(log.contains("SUMMARY: Cleaned 2 items, emptied 2 trash items, skipped 1"))
    }

    @Test("Zip listings count only app bundles and installer packages")
    func zipListingDetection() throws {
        #expect(CleanupRuleEvaluator.zipListingContainsInstaller("Foo.app/\nFoo.app/Contents/Info.plist\n"))
        #expect(CleanupRuleEvaluator.zipListingContainsInstaller("Install.pkg\n"))
        #expect(CleanupRuleEvaluator.zipListingContainsInstaller("dist/Tool.mpkg/Contents/x\n"))
        #expect(!CleanupRuleEvaluator.zipListingContainsInstaller("photos/a.jpg\nnotes.txt\n"))
        #expect(!CleanupRuleEvaluator.zipListingContainsInstaller(""))
    }

    @Test("Real zip archives are inspected with unzip")
    func realZipInspection() throws {
        let base = try makeTempDirectory("Zip")
        defer { try? FileManager.default.removeItem(at: base) }
        let appSource = base.appendingPathComponent("src/Tool.app/Contents/Info.plist")
        try writeFile(appSource, bytes: 64)
        let textSource = base.appendingPathComponent("txt/readme.txt")
        try writeFile(textSource, bytes: 64)

        let appZip = base.appendingPathComponent("tool.zip").path
        let textZip = base.appendingPathComponent("text.zip").path
        #expect(try ProcessRunner.run("/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", base.appendingPathComponent("src/Tool.app").path, appZip]).status == 0)
        #expect(try ProcessRunner.run("/usr/bin/ditto", arguments: ["-c", "-k", textSource.path, textZip]).status == 0)

        #expect(CleanupRuleEvaluator.defaultZipContainsInstaller(atPath: appZip))
        #expect(!CleanupRuleEvaluator.defaultZipContainsInstaller(atPath: textZip))
        #expect(!CleanupRuleEvaluator.defaultZipContainsInstaller(atPath: base.appendingPathComponent("missing.zip").path))
    }
}

// MARK: - Uninstaller pieces

private final class CountingReceipts: PackageReceiptProviding, @unchecked Sendable {
    private let calls = Mutex(0)
    var callCount: Int { calls.withLock { $0 } }
    func allPackageIDs() -> [String] {
        calls.withLock { $0 += 1 }
        return ["com.example.tool.pkg"]
    }
}

private final class Clock: @unchecked Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: 1_000_000))
    var now: Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

@Suite("Uninstaller inventory and receipts")
struct UninstallerCoverageTests {
    @Test("Package receipts are cached, expire, and can be invalidated")
    func receiptCache() {
        let base = CountingReceipts()
        let clock = Clock()
        let cached = CachedPackageReceiptProvider(base: base, lifetime: 60, now: { clock.now })

        #expect(cached.allPackageIDs() == ["com.example.tool.pkg"])
        #expect(cached.allPackageIDs() == ["com.example.tool.pkg"])
        #expect(base.callCount == 1)

        clock.advance(61)
        _ = cached.allPackageIDs()
        #expect(base.callCount == 2)

        cached.invalidate()
        _ = cached.allPackageIDs()
        #expect(base.callCount == 3)
    }

    @Test("Apps nested inside other bundles are recognized")
    func nestedBundleDetection() {
        #expect(AppInventory.isNestedInsideBundle("/Applications/Xcode.app/Contents/Applications/Instruments.app"))
        #expect(AppInventory.isNestedInsideBundle("/Applications/Chat.app/Contents/Frameworks/Chat Framework.framework/Helpers/Chat Helper.app"))
        #expect(!AppInventory.isNestedInsideBundle("/Applications/Utilities/Tool.app"))
        #expect(!AppInventory.isNestedInsideBundle("/Applications/Tool.app"))
    }

    @Test("Inventory lists apps in subfolders once, skips nested helpers, and reads metadata")
    func inventoryOnFixture() async throws {
        let root = try makeTempDirectory("Inventory")
        defer { try? FileManager.default.removeItem(at: root) }

        func makeApp(_ url: URL, id: String, name: String, version: String) throws {
            let contents = url.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleIdentifier": id, "CFBundleName": name,
                "CFBundleShortVersionString": version, "CFBundleExecutable": name, "CFBundlePackageType": "APPL"
            ]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            try Data(repeating: 1, count: 8192).write(to: contents.appendingPathComponent("MacOS/\(name)"))
        }
        let outer = root.appendingPathComponent("Outer.app")
        try makeApp(outer, id: "com.example.outer", name: "Outer", version: "2.0")
        try makeApp(outer.appendingPathComponent("Contents/Helpers/Outer Helper.app"), id: "com.example.outer.helper", name: "Outer Helper", version: "2.0")
        try makeApp(root.appendingPathComponent("Utilities/Tool.app"), id: "com.example.tool", name: "Tool", version: "1.5")

        let apps = await AppInventory(applicationRoots: [root.path], useSpotlight: false).discoverApplications()
        #expect(apps.map(\.name) == ["Outer", "Tool"])
        let tool = try #require(apps.last)
        #expect(tool.bundleIdentifier == "com.example.tool")
        #expect(tool.version == "1.5")
        #expect(tool.bundleSizeBytes >= 8192)
        #expect(!tool.isAppStoreApp)
        #expect(tool.teamIdentifier == nil)
    }
}

// MARK: - Settings, logging, configuration

@Suite("Settings, logging, and configuration")
struct SettingsAndLoggingTests {
    @Test("Settings clamp thresholds, persist across instances, and expand ~ in path exclusions")
    @MainActor
    func settingsPersistence() throws {
        let suite = "com.sajad.MacCleaner.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppSettingsStore(userDefaults: defaults)
        store.logAgeThresholdDays = 0
        #expect(store.logAgeThresholdDays == 1)
        store.oldInstallerAgeThresholdDays = 9999
        #expect(store.oldInstallerAgeThresholdDays == 365)
        store.showDockIcon = false
        store.skipRunningAppCaches = false
        store.addExclusion(kind: .path, rawValue: "~/Projects/keep/")
        store.addExclusion(kind: .path, rawValue: "   ")
        store.saveLastScanStats(date: Date(timeIntervalSince1970: 1_700_000_000), bytes: 123_456_789)

        let reloaded = AppSettingsStore(userDefaults: defaults)
        #expect(reloaded.logAgeThresholdDays == 1)
        #expect(reloaded.oldInstallerAgeThresholdDays == 365)
        #expect(reloaded.showDockIcon == false)
        #expect(reloaded.skipRunningAppCaches == false)
        #expect(reloaded.exclusions.map(\.value) == ["\(NSHomeDirectory())/Projects/keep"])
        let stats = try #require(reloaded.loadLastScanStats())
        #expect(stats.bytes == 123_456_789)
        #expect(stats.date == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(reloaded.snapshot.exclusions == reloaded.exclusions)

        defaults.set(-5, forKey: "settings.logAgeThresholdDays")
        #expect(AppSettingsStore(userDefaults: defaults).logAgeThresholdDays == 1)
    }

    @Test("Dry-run flag accepts YES/true/1 and the defaults key; rejects NO")
    func dryRunVariants() throws {
        let suite = "com.sajad.MacCleaner.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(DryRunConfig.isEnabled(arguments: ["app", "-dryRun", "true"], userDefaults: defaults))
        #expect(DryRunConfig.isEnabled(arguments: ["app", "-dryRun", "1"], userDefaults: defaults))
        #expect(!DryRunConfig.isEnabled(arguments: ["app", "-dryRun", "NO"], userDefaults: defaults))
        #expect(!DryRunConfig.isEnabled(arguments: ["app", "-dryRun"], userDefaults: defaults))
        defaults.set(true, forKey: "dryRun")
        #expect(DryRunConfig.isEnabled(arguments: ["app"], userDefaults: defaults))
    }

    @Test("Audit log has a header, tagged lines, and a summary")
    func actionLoggerFormat() async throws {
        let dir = try makeTempDirectory("Logger")
        defer { try? FileManager.default.removeItem(at: dir) }

        let logger = try ActionLogger(operationName: "Cleanup", isDryRun: true, logsDirectory: dir)
        await logger.log(action: "DELETED", path: "/tmp/a", bytes: 2048, reason: "test")
        await logger.log(action: "SKIPPED", path: "/tmp/b")
        try await logger.logSummary("done")

        let text = try String(contentsOf: logger.logFileURL, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 4)
        #expect(lines[0].contains("=== Mac Cleaner Cleanup (DRY-RUN) ==="))
        #expect(lines[1].contains("[DRY-RUN] DELETED: /tmp/a (2048 bytes) — test"))
        #expect(lines[2].hasSuffix("[DRY-RUN] SKIPPED: /tmp/b"))
        #expect(lines[3].hasSuffix("SUMMARY: done"))
        #expect(logger.logFileURL.pathExtension == "log")
        #expect(!logger.logFileURL.lastPathComponent.contains(":"))
    }

    @Test("Disk capacity math clamps and the startup volume is readable")
    func diskCapacity() throws {
        let info = DiskCapacityInfo(availableBytes: 25, totalBytes: 100)
        #expect(info.usedBytes == 75)
        #expect(info.usedFraction == 0.75)
        #expect(DiskCapacityInfo(availableBytes: 200, totalBytes: 100).usedBytes == 0)
        #expect(DiskCapacityInfo(availableBytes: -1, totalBytes: 0).usedFraction == 0)

        let live = try #require(DiskSpaceService.startupVolumeCapacity())
        #expect(live.totalBytes > 0)
        #expect(live.availableBytes <= live.totalBytes)
    }
}
