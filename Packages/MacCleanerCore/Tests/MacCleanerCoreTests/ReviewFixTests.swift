import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

private struct NoReceipts: PackageReceiptProviding {
    func allPackageIDs() -> [String] { [] }
}

private struct RecycleFailed: Error, LocalizedError {
    var errorDescription: String? { "Permission denied" }
}

/// Runtime whose Trash move always fails, as with a root-owned app bundle.
private final class FailingRecycleRuntime: UninstallerRuntimeProviding, @unchecked Sendable {
    var bootedOutAgents: [String] = []
    var recycled: [String] = []

    func runningInstances(bundleIdentifier: String) -> [pid_t] { [] }
    func terminateApplication(pid: pid_t, force: Bool) -> Bool { true }
    func bootoutUserAgent(uid: UInt32, plistPath: String) throws {
        bootedOutAgents.append(plistPath)
    }
    func recycleToTrash(url: URL) async throws -> URL? {
        recycled.append(url.path)
        throw RecycleFailed()
    }
}

@Suite("Review fix regression tests")
struct ReviewFixTests {
    private func makeTempBase(_ label: String) -> URL {
        URL(filePath: "/tmp").appendingPathComponent("MacCleaner\(label)-\(UUID().uuidString)", isDirectory: true)
    }

    private func createFakeApp(at bundleURL: URL, bundleID: String, name: String) throws {
        let macOS = bundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleName": name,
            "CFBundleExecutable": name,
            "CFBundlePackageType": "APPL"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
        try Data(repeating: 0xAB, count: 4096).write(to: macOS.appendingPathComponent(name))
    }

    private func writeFile(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 2048).write(to: url)
    }

    @Test("A failed app Trash move does not block the other selected items")
    func failedAppTrashDoesNotBlockLeftovers() async throws {
        let base = makeTempBase("TrashFail")
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let appsDir = home.appendingPathComponent("Applications", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let appURL = appsDir.appendingPathComponent("Stuck.app")
        try createFakeApp(at: appURL, bundleID: "com.vendor.Stuck", name: "Stuck")
        let cache = home.appendingPathComponent("Library/Caches/com.vendor.Stuck/data.bin")
        let agent = home.appendingPathComponent("Library/LaunchAgents/com.vendor.Stuck.plist")
        try writeFile(cache)
        try writeFile(agent)

        let discovered = await AppInventory(applicationRoots: [appsDir.path], useSpotlight: false).discoverApplications()
        let app = try #require(discovered.first)
        let leftovers = LeftoverFinder(homeDirectory: home.path, packageReceiptProvider: NoReceipts())
            .findLeftovers(for: app, allInstalledApps: discovered)
        #expect(leftovers.contains { $0.kind == .userLaunchAgent && $0.isSelected })

        let runtime = FailingRecycleRuntime()
        let report = try await UninstallerService().uninstall(
            plans: [UninstallSelectionPlan(app: app, leftovers: leftovers)],
            homeDirectory: home.path,
            allowedApplicationRoots: [appsDir.path],
            dryRun: false,
            logsDirectory: base.appendingPathComponent("Logs"),
            runtime: runtime
        )

        // Every selected item is attempted, each failure reported on its own.
        #expect(runtime.recycled.count == 3)
        #expect(runtime.recycled.contains { $0.hasSuffix("/Home/Applications/Stuck.app") })
        #expect(runtime.bootedOutAgents.count == 1)
        #expect(report.uninstalledApps.isEmpty)
        #expect(report.failedItems.count == 3)
        #expect(report.appsStillInstalled.map(\.displayName) == ["Stuck"])
        #expect(report.failedItems.allSatisfy { $0.status == .failed(reason: "Permission denied") })
        #expect(FileManager.default.fileExists(atPath: appURL.path))
    }

    @Test("External volumes are not cleanup roots; only their per-user Trash is")
    func volumesRootRestrictedToTrash() throws {
        let policy = PathPolicy()
        #expect(throws: PathValidationError.self) {
            try policy.validate(
                path: "/Volumes/SomeDisk/Photos/holiday.jpg",
                context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
            )
        }

        let base = makeTempBase("Volumes")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Disk"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: base.appendingPathComponent("Boot").path,
            withDestinationPath: "/"
        )

        let roots = PathPolicy.volumeTrashRoots(volumesDirectory: base.path, uid: 501)
        #expect(roots == [PathPolicy.cleanLexicalPath("\(base.path)/Disk/.Trashes/501")])
    }

    @Test("Vendor-named cache folders count as in use while a vendor app runs")
    func vendorCacheFoldersMatchRunningApps() {
        let chromeRunning = RunningAppSnapshot(bundleIdentifiers: ["com.google.Chrome"])
        #expect(chromeRunning.matches(name: "Google", bundleIdentifier: "Google"))
        #expect(!chromeRunning.matches(name: "Mozilla", bundleIdentifier: "Mozilla"))
        #expect(!RunningAppSnapshot().matches(name: "Google", bundleIdentifier: "Google"))
    }

    @Test("Application Scripts and group.<bundleID> containers are high-confidence leftovers")
    func findsApplicationScriptsAndGroupContainers() async throws {
        let base = makeTempBase("Leftovers")
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let appsDir = home.appendingPathComponent("Applications", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        try createFakeApp(at: appsDir.appendingPathComponent("Boxed.app"), bundleID: "com.vendor.Boxed", name: "Boxed")
        try writeFile(home.appendingPathComponent("Library/Application Scripts/com.vendor.Boxed/run.scpt"))
        try writeFile(home.appendingPathComponent("Library/Application Scripts/com.vendor.Boxed.Share/run.scpt"))
        try writeFile(home.appendingPathComponent("Library/Group Containers/group.com.vendor.Boxed/db.sqlite"))
        try writeFile(home.appendingPathComponent("Library/Group Containers/group.com.vendor.BoxedPro/db.sqlite"))

        let discovered = await AppInventory(applicationRoots: [appsDir.path], useSpotlight: false).discoverApplications()
        let app = try #require(discovered.first)
        let leftovers = LeftoverFinder(homeDirectory: home.path, packageReceiptProvider: NoReceipts())
            .findLeftovers(for: app, allInstalledApps: discovered)

        let scripts = leftovers.filter { $0.kind == .userApplicationScripts }
        #expect(Set(scripts.map(\.displayName)) == ["com.vendor.Boxed", "com.vendor.Boxed.Share"])
        let groups = leftovers.filter { $0.kind == .userGroupContainer }
        #expect(groups.map(\.displayName) == ["group.com.vendor.Boxed"])
        #expect((scripts + groups).allSatisfy { $0.confidence == .high && $0.isSelected })
    }

    @Test("Log lines reach the file before the summary is written")
    func loggerWritesLinesImmediately() async throws {
        let base = makeTempBase("Logger")
        defer { try? FileManager.default.removeItem(at: base) }

        let logger = try ActionLogger(operationName: "Cleanup", isDryRun: false, logsDirectory: base)
        await logger.log(action: "DELETED", path: "/tmp/example", bytes: 10)

        let content = try String(contentsOf: await logger.logFileURL, encoding: .utf8)
        #expect(content.contains("DELETED: /tmp/example (10 bytes)"))
        #expect(!content.contains("SUMMARY"))
    }
}
