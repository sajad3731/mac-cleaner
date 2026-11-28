import AppKit
import Darwin
import Foundation
import MacCleanerCore
import MacCleanerShared
import Synchronization
import Testing

/// Read-only checks against this Mac's real home folder, apps, and launchd jobs.
/// Opt-in: `MACCLEANER_LIVE_SMOKE=1 ./Scripts/run-tests.sh`.
/// Everything runs in dry-run mode; mutating runtime calls are recorded and must never happen.
private let liveSmokeEnabled = ProcessInfo.processInfo.environment["MACCLEANER_LIVE_SMOKE"] == "1"

/// Live read-only queries, recorded mutations.
private final class ReadOnlyRuntime: UninstallerRuntimeProviding, @unchecked Sendable {
    private let live = LiveUninstallerRuntime()
    private let mutations = Mutex<[String]>([])
    var recordedMutations: [String] { mutations.withLock { $0 } }

    func runningInstances(bundleIdentifier: String) -> [pid_t] {
        live.runningInstances(bundleIdentifier: bundleIdentifier)
    }
    func runningProcesses() -> [RunningProcessInfo] {
        live.runningProcesses()
    }
    func terminateApplication(pid: pid_t, force: Bool) -> Bool {
        mutations.withLock { $0.append("terminateApplication \(pid)") }
        return false
    }
    func bootoutUserAgent(uid: UInt32, plistPath: String) throws {
        mutations.withLock { $0.append("bootout \(plistPath)") }
    }
    func recycleToTrash(url: URL) async throws -> URL? {
        mutations.withLock { $0.append("recycle \(url.path)") }
        return nil
    }
    func terminateProcess(pid: pid_t) async -> Bool {
        mutations.withLock { $0.append("terminateProcess \(pid)") }
        return false
    }
}

private final class RecordingExecutor: PrivilegedExecuting, @unchecked Sendable {
    private let calls = Mutex(0)
    var callCount: Int { calls.withLock { $0 } }
    func execute(
        _ operations: [PrivilegedOperation],
        validator: PrivilegedOperationValidator,
        prompt: String
    ) async throws -> [PrivilegedOperationResult] {
        calls.withLock { $0 += 1 }
        return operations.map { _ in PrivilegedOperationResult(status: .failed("Recorded only.")) }
    }
}

@Suite("Live read-only smoke tests", .enabled(if: liveSmokeEnabled), .serialized)
struct LiveSmokeTests {
    private func tempLogs() throws -> URL {
        let url = URL(filePath: "/private/tmp").appendingPathComponent("MacCleanerLiveLogs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Checks this Mac's apps for updates online", .enabled(if: ProcessInfo.processInfo.environment["MACCLEANER_LIVE_NETWORK"] == "1"))
    func appUpdates() async throws {
        let started = Date()
        let apps = await AppInventory().discoverApplications()
        let candidates = apps.compactMap(UpdateCandidate.from)
        print("[live] updater: \(candidates.count) apps, \(candidates.filter { $0.sparkleFeed != nil }.count) Sparkle, \(candidates.filter(\.isAppStoreApp).count) App Store")
        let report = await AppUpdateChecker().check(candidates)
        print("[live] updater: \(report.updates.count) update(s), \(report.upToDateCount) current, \(report.uncheckedCount) unchecked, \(report.failures.count) failed in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        for update in report.updates {
            print("[live] update \(update.appName) \(update.installedVersion) -> \(update.latestVersion) via \(update.source.title)")
        }
        for failure in report.failures {
            print("[live] update failed \(failure.appName) (\(failure.source)): \(failure.reason)")
        }
    }

    @Test("Malware scan of this Mac; dry-run removal moves nothing")
    func malwareScan() async throws {
        let logs = try tempLogs()
        defer { try? FileManager.default.removeItem(at: logs) }
        let started = Date()
        let jobs = BackgroundItemScanner(includeAppleLabels: true).scan()
        let logins = (try? SystemEventsLoginItems().list()) ?? []
        let context = MalwareScanContext.live(backgroundItems: jobs, loginItems: logins)
        print("[live] malware: XProtect \(context.rules?.version ?? "?") with \(context.rules?.count ?? 0) rules")
        let findings = MalwareScanner.scan(context)
        print("[live] malware: \(findings.count) finding(s) in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        for finding in findings {
            print("[live] malware \(finding.severity) \(finding.kind.rawValue): \(finding.title) — \(finding.path) [\(finding.signing?.title ?? "-")]")
        }
        let runtime = ReadOnlyRuntime()
        let executor = RecordingExecutor()
        let remover = MalwareRemover(backgroundItems: BackgroundItemService(runtime: runtime, privilegedExecutor: executor), runtime: runtime, privilegedExecutor: executor)
        _ = try await remover.remove(findings, dryRun: true, logsDirectory: logs)
        #expect(runtime.recordedMutations.isEmpty)
        #expect(executor.callCount == 0)
    }

    @Test("Samples memory, CPU, and heavy processes; dry-run maintenance runs nothing")
    func performanceAndMaintenance() async throws {
        let monitor = PerformanceMonitor()
        _ = monitor.sample()
        try await Task.sleep(for: .seconds(1))
        let snapshot = monitor.sample()
        let memory = snapshot.memory
        print("[live] memory used \(memory.usedBytes.formatted(.byteCount(style: .memory))) of \(memory.totalBytes.formatted(.byteCount(style: .memory))), app \(memory.appBytes.formatted(.byteCount(style: .memory))), wired \(memory.wiredBytes.formatted(.byteCount(style: .memory))), compressed \(memory.compressedBytes.formatted(.byteCount(style: .memory))), swap \(memory.swapUsedBytes.formatted(.byteCount(style: .memory))), pressure \(memory.pressure)")
        print("[live] cpu busy \(Int(snapshot.cpu.busyFraction * 100))% load \(snapshot.cpu.loadAverage.0)")
        for process in snapshot.processes.sorted(by: { $0.memoryBytes > $1.memoryBytes }).prefix(5) {
            print("[live] process \(process.name) cpu \(Int(process.cpuFraction * 100))% mem \(process.memoryBytes.formatted(.byteCount(style: .memory))) canQuit=\(process.canQuit)")
        }
        let logs = try tempLogs()
        defer { try? FileManager.default.removeItem(at: logs) }
        let results = try await MaintenanceRunner().run(Set(MaintenanceTaskID.allCases), dryRun: true, logsDirectory: logs)
        #expect(results.allSatisfy { $0.isDryRun })
    }

    @Test("Lists privacy items and app permissions; dry runs change nothing")
    func privacyAndPermissions() async throws {
        let logs = try tempLogs()
        defer { try? FileManager.default.removeItem(at: logs) }
        let running = await MainActor.run { Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)) }
        let sources = PrivacyScanner.scan(runningBundleIDs: running)
        for source in sources {
            for item in source.items {
                print("[live] privacy \(source.name) running=\(source.isRunning) \(item.kind.rawValue): \(item.paths.count) file(s), fda=\(item.needsFullDiskAccess)")
            }
        }
        let items = sources.flatMap(\.items)
        let paths = items.flatMap(\.paths)
        let report = try await PrivacyCleaner().clean(items: items, sources: sources, runningBundleIDs: running, dryRun: true, logsDirectory: logs, restartSharedFileList: {
            Issue.record("Dry run must not restart sharedfilelistd")
        })
        #expect(report.isDryRun)
        #expect(paths.allSatisfy { FileManager.default.fileExists(atPath: $0) })

        do {
            let grants = try PermissionsReader.readAll()
            let services = Set(grants.map { $0.info.title }).sorted()
            print("[live] permissions: \(grants.count) grant(s) in \(services)")
            #expect(grants.allSatisfy { !$0.client.hasPrefix("com.apple.") })
        } catch PermissionReadError.needsFullDiskAccess {
            print("[live] permissions: needs Full Disk Access")
        }
    }

    @Test("Lists this Mac's Trash bins; dry-run emptying keeps every item")
    func trashBins() async throws {
        let logs = try tempLogs()
        defer { try? FileManager.default.removeItem(at: logs) }
        let running = await MainActor.run { RunningAppSnapshot.current() }
        let env = CleanupEnvironment(
            settings: AppSettingsSnapshot(showDockIcon: true, skipRunningAppCaches: true, logAgeThresholdDays: 7, oldInstallerAgeThresholdDays: 30, exclusions: []),
            runningApps: running,
            hasFullDiskAccess: PermissionsService.hasFullDiskAccess(),
            helperStatus: .notInstalled
        )
        let bins = TrashBinScanner.scan(environment: env)
        #expect(bins.first?.kind == .home)
        for bin in bins {
            print("[live] trash bin \(bin.name) readable=\(bin.isReadable) items=\(bin.items.count) \(bin.totalBytes.formatted(.byteCount(style: .file)))")
        }
        let items = bins.flatMap(\.items)
        let report = try await Cleaner().clean(items: items, environment: env, dryRun: true, logsDirectory: logs)
        #expect(report.isDryRun)
        #expect(items.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test("Lists this Mac's launchd jobs and login items; dry-run removal changes nothing")
    func backgroundAndLoginItems() async throws {
        let logs = try tempLogs()
        defer { try? FileManager.default.removeItem(at: logs) }

        let items = BackgroundItemScanner().scan()
        #expect(items.allSatisfy { !$0.label.hasPrefix("com.apple.") })
        for item in items {
            print("[live] \(item.kind.rawValue) \(item.label) owner=\(item.ownerName) enabled=\(item.isEnabled) loaded=\(item.isLoaded) missing=\(item.isProgramMissing)")
        }

        let runtime = ReadOnlyRuntime()
        let executor = RecordingExecutor()
        let service = BackgroundItemService(runtime: runtime, privilegedExecutor: executor)
        let report = try await service.remove(items, dryRun: true, logsDirectory: logs)
        #expect(report.removedIDs.count + report.failures.count == items.count)
        #expect(runtime.recordedMutations.isEmpty)
        #expect(executor.callCount == 0)
        for item in items {
            #expect(FileManager.default.fileExists(atPath: item.plistPath))
        }

        do {
            let logins = try SystemEventsLoginItems().list()
            print("[live] login items: \(logins.map(\.name))")
        } catch StartupItemError.automationDenied {
            print("[live] login items: Automation permission not granted")
        }
    }

    @Test("Scans every category on this Mac and dry-run cleans the selection without touching files")
    func scanAndDryRunClean() async throws {
        let logs = try tempLogs()
        defer { try? FileManager.default.removeItem(at: logs) }

        let running = await MainActor.run { RunningAppSnapshot.current() }
        let settings = AppSettingsSnapshot(
            showDockIcon: true,
            skipRunningAppCaches: true,
            logAgeThresholdDays: 7,
            oldInstallerAgeThresholdDays: 30,
            exclusions: []
        )
        let env = CleanupEnvironment(
            settings: settings,
            runningApps: running,
            hasFullDiskAccess: PermissionsService.hasFullDiskAccess(),
            helperStatus: HelperClient().currentStatus()
        )

        let clock = ContinuousClock()
        let started = clock.now
        let results = try await Scanner().scan(environment: env)
        let scanDuration = clock.now - started
        #expect(results.map(\.id) == CleanupCategoryID.allCases)

        let policy = PathPolicy()
        for category in results {
            print("[live] \(category.id.rawValue): \(category.items.count) items, \(category.totalBytes.formatted(.byteCount(style: .file)))\(category.accessState.lockReason.map { " (locked: \($0))" } ?? "")")
            for item in category.items where item.action != .simctlDeleteUnavailable {
                #expect(item.path.hasPrefix("/"))
                #expect(item.sizeBytes >= 0)
                // Nothing a scan offers may sit on the deny list.
                #expect((try? policy.checkHardcodedDenyList(item.path, context: .cleanupOrLeftover(allowedRoots: []))) != nil, "denied path offered: \(item.path)")
            }
        }
        print("[live] scan took \(scanDuration)")

        let selected = results.flatMap(\.items).filter(\.isSelected)
        let sample = selected.prefix(25).map(\.path)
        let report = try await Cleaner().clean(items: selected, environment: env, dryRun: true, logsDirectory: logs)
        #expect(report.isDryRun)
        for path in sample {
            var st = stat()
            #expect(lstat(path, &st) == 0, "dry run removed \(path)")
        }
        let log = try String(contentsOf: report.logFileURL, encoding: .utf8)
        #expect(log.contains("(DRY-RUN)"))
        print("[live] dry-run clean: \(report.cleanedCount) items, \(report.freedBytes.formatted(.byteCount(style: .file))), \(report.skippedItems.count) skipped")
    }

    @Test("Discovers installed apps, finds leftovers, and dry-runs an uninstall without side effects")
    func inventoryLeftoversAndDryRunUninstall() async throws {
        let logs = try tempLogs()
        defer { try? FileManager.default.removeItem(at: logs) }

        let clock = ContinuousClock()
        let started = clock.now
        let apps = await AppInventory().discoverApplications()
        print("[live] inventory: \(apps.count) apps in \(clock.now - started)")
        #expect(!apps.isEmpty)
        #expect(apps.allSatisfy { !AppInventory.isNestedInsideBundle($0.bundleURL.path) })
        #expect(apps.allSatisfy { $0.bundleIdentifier != AppConstants.bundleIdentifier })
        #expect(apps.allSatisfy { !$0.bundleURL.path.hasPrefix("/System/") })
        #expect(Set(apps.map(\.id)).count == apps.count)

        let finder = LeftoverFinder(packageReceiptProvider: CachedPackageReceiptProvider())
        let sample = Array(apps.prefix(8))
        var plans: [UninstallSelectionPlan] = []
        for app in sample {
            let leftoverStart = clock.now
            let leftovers = finder.findLeftovers(for: app, allInstalledApps: apps)
            print("[live] \(app.name): \(leftovers.count) leftovers (\(leftovers.filter(\.isSelected).count) checked) in \(clock.now - leftoverStart)")
            for leftover in leftovers where leftover.kind != .packageReceipt {
                var st = stat()
                #expect(lstat(leftover.path, &st) == 0, "missing leftover \(leftover.path)")
            }
            plans.append(UninstallSelectionPlan(app: app, leftovers: leftovers))
        }

        let running = await MainActor.run {
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        }
        let removed = RemovedAppFinder().findRemovedApps(installedApps: apps, runningBundleIdentifiers: running)
        #expect(removed.allSatisfy { $0.isRemoved })
        let installedIDs = Set(apps.compactMap { $0.bundleIdentifier?.lowercased() })
        for app in removed {
            let id = try #require(app.bundleIdentifier)
            #expect(!installedIDs.contains(id.lowercased()))
            #expect(!id.lowercased().hasPrefix("com.apple."))
            let leftovers = finder.findLeftovers(for: app, allInstalledApps: apps)
            print("[live] removed app \(app.name) (\(id)): \(leftovers.count) leftovers, \(leftovers.reduce(Int64(0)) { $0 + $1.sizeBytes }.formatted(.byteCount(style: .file)))")
            for leftover in leftovers {
                print("[live]     \(leftover.isSelected ? "x" : " ") \(leftover.confidence.rawValue) \(leftover.path)")
            }
            plans.append(UninstallSelectionPlan(app: app, leftovers: leftovers))
        }

        let runtime = ReadOnlyRuntime()
        let executor = RecordingExecutor()
        let report = try await UninstallerService().uninstall(
            plans: plans,
            allowedApplicationRoots: Array(Set(sample.map { $0.bundleURL.deletingLastPathComponent().path } + ["/Applications", "\(NSHomeDirectory())/Applications"])),
            dryRun: true,
            logsDirectory: logs,
            runtime: runtime,
            privilegedExecutor: executor
        )
        #expect(report.isDryRun)
        #expect(runtime.recordedMutations.isEmpty, "mutations in dry run: \(runtime.recordedMutations)")
        #expect(executor.callCount == 0)
        for app in sample {
            #expect(FileManager.default.fileExists(atPath: app.bundleURL.path))
        }
        print("[live] dry-run uninstall: \(report.succeededItems.count) planned, \(report.failedItems.count) failed")
        for failure in report.failedItems {
            print("[live]   failed: \(failure.path) — \(failure.status)")
        }
    }
}
