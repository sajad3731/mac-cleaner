import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

private struct StubPackageReceiptProvider: PackageReceiptProviding {
    let ids: [String]
    func allPackageIDs() -> [String] { ids }
}

private final class StubUninstallerRuntime: UninstallerRuntimeProviding, @unchecked Sendable {
    let tempTrashDir: URL
    var runningPIDsByBundleID: [String: [pid_t]]
    var terminatedCalls: [(pid_t, Bool)] = []
    var bootedOutAgents: [String] = []
    var recycledSources: [String] = []

    init(tempTrashDir: URL, runningPIDsByBundleID: [String: [pid_t]] = [:]) {
        self.tempTrashDir = tempTrashDir
        self.runningPIDsByBundleID = runningPIDsByBundleID
    }

    func runningInstances(bundleIdentifier: String) -> [pid_t] {
        runningPIDsByBundleID[bundleIdentifier] ?? []
    }

    func terminateApplication(pid: pid_t, force: Bool) -> Bool {
        terminatedCalls.append((pid, force))
        runningPIDsByBundleID = [:]
        return true
    }

    func bootoutUserAgent(uid: UInt32, plistPath: String) throws {
        bootedOutAgents.append(plistPath)
    }

    func recycleToTrash(url: URL) async throws -> URL? {
        try FileManager.default.createDirectory(at: tempTrashDir, withIntermediateDirectories: true)
        let dest = tempTrashDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: dest)
        recycledSources.append(url.path)
        return dest
    }
}

@Suite("Uninstaller Inventory, Leftovers, and Trash Flow Tests")
struct UninstallerTests {
    private func createFakeAppBundle(
        at bundleURL: URL,
        bundleID: String,
        name: String,
        version: String = "1.2.3",
        isMAS: Bool = false
    ) throws {
        let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundleShortVersionString": version,
            "CFBundleExecutable": name,
            "CFBundlePackageType": "APPL"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))
        try Data(repeating: 0xAB, count: 4096).write(to: macOS.appendingPathComponent(name))

        if isMAS {
            let receiptDir = contents.appendingPathComponent("_MASReceipt", isDirectory: true)
            try FileManager.default.createDirectory(at: receiptDir, withIntermediateDirectories: true)
            try Data("mas".utf8).write(to: receiptDir.appendingPathComponent("receipt"))
        }
    }

    private func writeLeftover(at path: URL, bytes: Int = 2048) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: bytes).write(to: path)
    }

    @Test("Discovers fake third-party and App Store apps while excluding Mac Cleaner itself")
    func inventoryDiscoversFakeAppsAndExcludesSelf() async throws {
        let base = URL(filePath: "/tmp").appendingPathComponent("MacCleanerInv-\(UUID().uuidString)", isDirectory: true)
        let appsDir = base.appendingPathComponent("Applications", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        try createFakeAppBundle(
            at: appsDir.appendingPathComponent("DemoApp.app"),
            bundleID: "com.vendor.DemoApp",
            name: "DemoApp",
            version: "2.0.0",
            isMAS: false
        )
        try createFakeAppBundle(
            at: appsDir.appendingPathComponent("StoreApp.app"),
            bundleID: "com.vendor.StoreApp",
            name: "StoreApp",
            version: "3.1.0",
            isMAS: true
        )
        try createFakeAppBundle(
            at: appsDir.appendingPathComponent("Mac Cleaner.app"),
            bundleID: AppConstants.bundleIdentifier,
            name: AppConstants.displayName
        )

        let inventory = AppInventory(applicationRoots: [appsDir.path], useSpotlight: false)
        let discovered = await inventory.discoverApplications()

        #expect(discovered.count == 2)
        let demo = try #require(discovered.first { $0.bundleIdentifier == "com.vendor.DemoApp" })
        let store = try #require(discovered.first { $0.bundleIdentifier == "com.vendor.StoreApp" })
        #expect(demo.isAppStoreApp == false)
        #expect(demo.version == "2.0.0")
        #expect(demo.bundleSizeBytes > 0)
        #expect(store.isAppStoreApp == true)
    }

    @Test("Matches leftovers with accurate confidence, substring safety, and team container sharing guard")
    func leftoverMatchingConfidenceAndTeamGuard() throws {
        let base = URL(filePath: "/tmp").appendingPathComponent("MacCleanerLeftovers-\(UUID().uuidString)", isDirectory: true)
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let sysLib = base.appendingPathComponent("SysLib", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let appURL = home.appendingPathComponent("Applications/DemoApp.app")
        try createFakeAppBundle(at: appURL, bundleID: "com.vendor.DemoApp", name: "DemoApp")

        let demoApp = InstalledApp(
            name: "DemoApp",
            bundleFilename: "DemoApp",
            bundleIdentifier: "com.vendor.DemoApp",
            version: "1.0",
            bundleURL: appURL,
            bundleSizeBytes: 4096,
            lastUsedDate: nil,
            isAppStoreApp: false,
            teamIdentifier: "TEAM123456"
        )
        let companionApp = InstalledApp(
            name: "Companion",
            bundleFilename: "Companion",
            bundleIdentifier: "com.vendor.Companion",
            version: "1.0",
            bundleURL: home.appendingPathComponent("Applications/Companion.app"),
            bundleSizeBytes: 4096,
            lastUsedDate: nil,
            isAppStoreApp: false,
            teamIdentifier: "TEAM123456"
        )

        let userLib = home.appendingPathComponent("Library")
        // High confidence matches
        try writeLeftover(at: userLib.appendingPathComponent("Application Support/com.vendor.DemoApp/state.db"))
        try writeLeftover(at: userLib.appendingPathComponent("Caches/com.vendor.DemoApp/cache.dat"))
        try writeLeftover(at: userLib.appendingPathComponent("HTTPStorages/com.vendor.DemoApp/http"))
        try writeLeftover(at: userLib.appendingPathComponent("WebKit/com.vendor.DemoApp/wk"))
        try writeLeftover(at: userLib.appendingPathComponent("Cookies/com.vendor.DemoApp.binarycookies"))
        try writeLeftover(at: userLib.appendingPathComponent("Preferences/com.vendor.DemoApp.plist"))
        try writeLeftover(at: userLib.appendingPathComponent("Preferences/ByHost/com.vendor.DemoApp.ABC123.plist"))
        try writeLeftover(at: userLib.appendingPathComponent("Saved Application State/com.vendor.DemoApp.savedState/data.data"))
        try writeLeftover(at: userLib.appendingPathComponent("Containers/com.vendor.DemoApp/Data/x"))
        try writeLeftover(at: userLib.appendingPathComponent("Containers/com.vendor.DemoApp.ShareExt/Data/x"))
        try writeLeftover(at: userLib.appendingPathComponent("Logs/com.vendor.DemoApp/app.log"))
        try writeLeftover(at: userLib.appendingPathComponent("LaunchAgents/com.vendor.DemoApp.agent.plist"))

        // Low confidence exact name match
        try writeLeftover(at: userLib.appendingPathComponent("Application Support/DemoApp/notes.txt"))

        // Team Group Container
        try writeLeftover(at: userLib.appendingPathComponent("Group Containers/TEAM123456.shared/shared.db"))

        // Short substring / unrelated prefix traps (MUST NOT match!)
        try writeLeftover(at: userLib.appendingPathComponent("Application Support/Demo/unrelated.db"))
        try writeLeftover(at: userLib.appendingPathComponent("Preferences/com.vendor.Demo.plist"))
        try writeLeftover(at: userLib.appendingPathComponent("LaunchAgents/com.vendor.DemoAppExtra.plist"))

        // Root leftovers
        try writeLeftover(at: sysLib.appendingPathComponent("LaunchDaemons/com.vendor.DemoApp.helper.plist"))
        try writeLeftover(at: sysLib.appendingPathComponent("PrivilegedHelperTools/com.vendor.DemoApp.helper"))
        try writeLeftover(at: sysLib.appendingPathComponent("Application Support/com.vendor.DemoApp/config"))

        let finder = LeftoverFinder(
            homeDirectory: home.path,
            systemLibraryDirectory: sysLib.path,
            packageReceiptProvider: StubPackageReceiptProvider(ids: [
                "com.vendor.DemoApp.pkg",
                "com.vendor.DemoAppExtra.pkg",
                "com.other.app"
            ])
        )

        // When companion app with same team is installed, Group Container is NOT offered.
        let withSibling = finder.findLeftovers(for: demoApp, allInstalledApps: [demoApp, companionApp])
        #expect(!withSibling.contains { $0.kind == .userGroupContainer })

        // Verify short substrings never matched.
        #expect(!withSibling.contains { $0.path.contains("/Demo/") || $0.path.hasSuffix("com.vendor.Demo.plist") || $0.path.contains("DemoAppExtra") })

        // Verify high vs low confidence and defaults.
        let highItems = withSibling.filter { $0.confidence == .high }
        let lowItems = withSibling.filter { $0.confidence == .low }
        #expect(highItems.count == 16) // 12 user + 3 root files + 1 pkg receipt
        #expect(highItems.allSatisfy { $0.isSelected })
        #expect(lowItems.count == 1)
        #expect(lowItems.allSatisfy { !$0.isSelected })

        // When no sibling app shares teamID, Group Container IS shown as low confidence & unchecked.
        let alone = finder.findLeftovers(for: demoApp, allInstalledApps: [demoApp])
        let groupItems = alone.filter { $0.kind == .userGroupContainer }
        #expect(groupItems.count == 1)
        #expect(groupItems.first?.confidence == .low)
        #expect(groupItems.first?.isSelected == false)
    }

    @Test("Executes uninstall dry-run and temp-fixture Trash move respecting running app and unchecked leftovers")
    func executesDryRunAndTempFixtureUninstall() async throws {
        let base = URL(filePath: "/tmp").appendingPathComponent("MacCleanerUninstallRun-\(UUID().uuidString)", isDirectory: true)
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let appsDir = home.appendingPathComponent("Applications", isDirectory: true)
        let trashDir = base.appendingPathComponent("FakeTrash", isDirectory: true)
        let logsDir = base.appendingPathComponent("Logs", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let appURL = appsDir.appendingPathComponent("DemoApp.app")
        try createFakeAppBundle(at: appURL, bundleID: "com.vendor.DemoApp", name: "DemoApp")

        let highCache = home.appendingPathComponent("Library/Caches/com.vendor.DemoApp/data.bin")
        let highAgent = home.appendingPathComponent("Library/LaunchAgents/com.vendor.DemoApp.agent.plist")
        let lowSupport = home.appendingPathComponent("Library/Application Support/DemoApp/keep.txt")
        try writeLeftover(at: highCache)
        try writeLeftover(at: highAgent)
        try writeLeftover(at: lowSupport)

        let inventory = AppInventory(applicationRoots: [appsDir.path], useSpotlight: false)
        let discovered = await inventory.discoverApplications()
        let app = try #require(discovered.first)

        let finder = LeftoverFinder(
            homeDirectory: home.path,
            packageReceiptProvider: StubPackageReceiptProvider(ids: [])
        )
        let leftovers = finder.findLeftovers(for: app, allInstalledApps: discovered)

        let service = UninstallerService()
        let runtime = StubUninstallerRuntime(
            tempTrashDir: trashDir,
            runningPIDsByBundleID: ["com.vendor.DemoApp": [4242]]
        )

        // 1. Dry-run leaves everything untouched
        let dryReport = try await service.uninstall(
            plans: [UninstallSelectionPlan(app: app, leftovers: leftovers)],
            homeDirectory: home.path,
            allowedApplicationRoots: [appsDir.path],
            dryRun: true,
            logsDirectory: logsDir,
            runtime: runtime
        )
        #expect(dryReport.isDryRun == true)
        #expect(FileManager.default.fileExists(atPath: appURL.path))
        #expect(FileManager.default.fileExists(atPath: highCache.path))
        #expect(runtime.terminatedCalls.isEmpty)

        // 2. Live run inside temp fixture quits running app, boots out agent, moves app & high leftovers, keeps unchecked low leftovers
        let liveReport = try await service.uninstall(
            plans: [UninstallSelectionPlan(app: app, leftovers: leftovers)],
            homeDirectory: home.path,
            allowedApplicationRoots: [appsDir.path],
            dryRun: false,
            logsDirectory: logsDir,
            runtime: runtime
        )
        #expect(liveReport.failedItems.isEmpty)
        #expect(runtime.terminatedCalls.count == 1)
        #expect(runtime.bootedOutAgents.contains { $0.hasSuffix("/Library/LaunchAgents/com.vendor.DemoApp.agent.plist") })
        #expect(!FileManager.default.fileExists(atPath: appURL.path))
        #expect(!FileManager.default.fileExists(atPath: highCache.deletingLastPathComponent().path))
        #expect(!FileManager.default.fileExists(atPath: highAgent.path))
        #expect(FileManager.default.fileExists(atPath: lowSupport.path))
    }
}
