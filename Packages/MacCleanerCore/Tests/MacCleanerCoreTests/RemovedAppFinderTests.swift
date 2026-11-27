import Darwin
import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

private struct NoReceipts: PackageReceiptProviding {
    func allPackageIDs() -> [String] { [] }
}

/// Moves items by deleting them and records what was asked.
private final class DeletingRuntime: UninstallerRuntimeProviding, @unchecked Sendable {
    var recycled: [String] = []
    var quitRequests: [String] = []
    func runningInstances(bundleIdentifier: String) -> [pid_t] {
        quitRequests.append(bundleIdentifier)
        return []
    }
    func terminateApplication(pid: pid_t, force: Bool) -> Bool { true }
    func bootoutUserAgent(uid: UInt32, plistPath: String) throws {}
    func recycleToTrash(url: URL) async throws -> URL? {
        try FileManager.default.removeItem(at: url)
        recycled.append(url.path)
        return nil
    }
}

@Suite("Leftovers of removed apps")
struct RemovedAppFinderTests {
    private func makeHome() throws -> URL {
        let url = URL(filePath: "/private/tmp").appendingPathComponent("MacCleanerRemoved-\(UUID().uuidString)/Home")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ url: URL, bytes: Int = 1024) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 3, count: bytes).write(to: url)
    }

    private func container(_ home: URL, _ identifier: String) throws {
        let dir = home.appendingPathComponent("Library/Containers/\(identifier)")
        try write(dir.appendingPathComponent("Data/Library/state.bin"))
        let metadata: [String: Any] = ["MCMMetadataIdentifier": identifier, "MCMMetadataContentClass": 2]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(".com.apple.containermanagerd.metadata.plist"))
    }

    private func installed(_ identifier: String, name: String) -> InstalledApp {
        InstalledApp(
            name: name, bundleFilename: name, bundleIdentifier: identifier, version: "1",
            bundleURL: URL(filePath: "/Applications/\(name).app"), bundleSizeBytes: 1, lastUsedDate: nil,
            isAppStoreApp: false, teamIdentifier: nil
        )
    }

    @Test("Finds deleted apps from containers, saved state, and prefs; skips installed, related, running, Apple, and LaunchServices-known IDs")
    func findsOnlyTrulyRemovedApps() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }
        let lib = home.appendingPathComponent("Library")

        // Removed: sandboxed app, its extension, and a renamed copy in the Trash.
        try container(home, "com.example.gone.browser")
        try container(home, "com.example.gone.browser.ShareExtension")
        let trashed = home.appendingPathComponent(".Trash/Gone Browser.app/Contents")
        try FileManager.default.createDirectory(at: trashed, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.gone.browser", "CFBundleName": "Gone Browser"],
            format: .xml, options: 0
        ).write(to: trashed.appendingPathComponent("Info.plist"))
        // Removed: only an extension container is left (Office widgets).
        try container(home, "com.vendor.Office.widgetextension")
        // Removed: non-sandboxed app with prefs + caches; and one with saved window state.
        try write(lib.appendingPathComponent("Preferences/org.tool.Editor.plist"))
        try write(lib.appendingPathComponent("Caches/org.tool.Editor/cache.db"))
        try write(lib.appendingPathComponent("Saved Application State/io.studio.Paint.savedState/window.data"))

        // Not removed:
        try container(home, "com.example.installed")                 // installed
        try container(home, "com.example.installed.FinderSync")      // extension of an installed app
        try container(home, "com.apple.Notes")                       // Apple
        try container(home, "com.example.running")                   // running
        try container(home, "com.example.elsewhere")                 // LaunchServices finds it
        try container(home, "com.example.intrash")                   // LaunchServices only finds a Trash copy
        try write(lib.appendingPathComponent("Preferences/net.cli.tool.plist"))   // prefs alone are no evidence
        try container(home, "\(AppConstants.bundleIdentifier)")      // Mac Cleaner itself

        let trashCopy = home.appendingPathComponent(".Trash/In Trash.app")
        try FileManager.default.createDirectory(at: trashCopy, withIntermediateDirectories: true)
        let finder = RemovedAppFinder(homeDirectory: home.path) { identifier in
            switch identifier {
            case "com.example.elsewhere": return URL(filePath: "/Applications")   // exists
            case "com.example.intrash": return trashCopy
            default: return nil
            }
        }
        let removed = finder.findRemovedApps(
            installedApps: [installed("com.example.installed", name: "Installed")],
            runningBundleIdentifiers: ["com.example.running"]
        )

        #expect(removed.allSatisfy { $0.isRemoved })
        let byID = Dictionary(uniqueKeysWithValues: removed.map { ($0.bundleIdentifier ?? "", $0) })
        #expect(Set(byID.keys) == ["com.example.gone.browser", "com.vendor.Office", "org.tool.Editor", "io.studio.Paint", "com.example.intrash"])
        #expect(byID["com.example.gone.browser"]?.name == "Gone Browser")
        #expect(byID["com.vendor.Office"]?.name == "Office")
        #expect(byID["com.example.gone.browser"]?.id == "removed:com.example.gone.browser")
    }

    @Test("Guesses readable names and folds extensions into the parent ID")
    func namingAndRoots() {
        #expect(RemovedAppFinder.guessedName(for: "com.microsoft.onenote.mac") == "Onenote")
        #expect(RemovedAppFinder.guessedName(for: "com.duckduckgo.macos.browser") == "Duckduckgo")
        #expect(RemovedAppFinder.rootID(for: "com.microsoft.teams2.widgetextension") == "com.microsoft.teams2")
        #expect(RemovedAppFinder.rootID(for: "org.app.Name.ShareExtension") == "org.app.Name")
        #expect(RemovedAppFinder.rootID(for: "com.vendor.app") == "com.vendor.app")
    }

    @Test("Team-prefixed group containers and Application Scripts are found for installed and removed apps")
    func teamPrefixedContainersAndScripts() throws {
        let home = try makeHome()
        let base = home.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = home.appendingPathComponent("Library")
        let team = "HKE973VLUW"
        // Named after the bundle ID: high. Team-only names: low. Another app's declared group: never.
        for name in ["\(team).com.example.browser.dbp", "\(team).com.example.browser.subscription"] {
            try write(lib.appendingPathComponent("Group Containers/\(name)/data"))
            try write(lib.appendingPathComponent("Application Scripts/\(name)/script"))
        }
        // Group container already gone; only its scripts folder is left (the DuckDuckGo case).
        try write(lib.appendingPathComponent("Application Scripts/\(team).com.example.browser.app-configuration/script"))
        try write(lib.appendingPathComponent("Application Scripts/\(team).com.ex.ipc/script"))
        try write(lib.appendingPathComponent("Group Containers/\(team).com.example.shared/data"))
        try write(lib.appendingPathComponent("Group Containers/group.com.example.browser/data"))
        try write(lib.appendingPathComponent("Application Scripts/group.com.example.browser/script"))
        // Lookalikes that must not match.
        try write(lib.appendingPathComponent("Application Scripts/OTHERTEAM1.com.example.browserx/script"))
        try write(lib.appendingPathComponent("Application Scripts/notateam.com.example.browser/script"))

        let finder = LeftoverFinder(homeDirectory: home.path, systemLibraryDirectory: base.appendingPathComponent("SysLib").path, packageReceiptProvider: NoReceipts())
        let otherApp = InstalledApp(
            name: "Companion", bundleFilename: "Companion", bundleIdentifier: "com.vendor.companion", version: "1",
            bundleURL: URL(filePath: "/Applications/Companion.app"), bundleSizeBytes: 1, lastUsedDate: nil,
            isAppStoreApp: false, teamIdentifier: "ZZZZZZZZZZ", applicationGroups: ["\(team).com.example.shared"]
        )

        let removedApp = InstalledApp(
            name: "Browser", bundleFilename: "Browser", bundleIdentifier: "com.example.browser", version: "—",
            bundleURL: URL(filePath: "/Applications/Browser.app"), bundleSizeBytes: 0, lastUsedDate: nil,
            isAppStoreApp: false, teamIdentifier: nil, isRemoved: true
        )
        let leftovers = finder.findLeftovers(for: removedApp, allInstalledApps: [otherApp])
        let byName = Dictionary(grouping: leftovers, by: { ($0.path as NSString).lastPathComponent })
        func confidences(_ name: String) -> Set<LeftoverConfidence> { Set(byName[name]?.map(\.confidence) ?? []) }

        #expect(byName["\(team).com.example.browser.dbp"]?.count == 2)      // container + scripts
        #expect(confidences("\(team).com.example.browser.dbp") == [.high])
        #expect(confidences("\(team).com.example.browser.subscription") == [.high])
        #expect(confidences("\(team).com.example.browser.app-configuration") == [.high])
        #expect(byName["group.com.example.browser"]?.count == 2)
        #expect(confidences("\(team).com.ex.ipc") == [.low])              // team inferred from the names above
        #expect(byName["\(team).com.example.shared"] == nil)             // declared by another installed app
        #expect(byName["OTHERTEAM1.com.example.browserx"] == nil)
        #expect(byName["notateam.com.example.browser"] == nil)
        let highAllChecked = leftovers.filter { $0.confidence == .high }.allSatisfy { $0.isSelected }
        let lowAllUnchecked = leftovers.filter { $0.confidence == .low }.allSatisfy { !$0.isSelected }
        #expect(highAllChecked)
        #expect(lowAllUnchecked)

        #expect(LeftoverFinder.splitTeamPrefixedName("HKE973VLUW.com.ddg.ipc")?.team == "HKE973VLUW")
        #expect(LeftoverFinder.splitTeamPrefixedName("group.com.example") == nil)
    }

    @Test("Uninstalling a removed app moves only its leftovers and never touches an installed app at its guessed path")
    func uninstallLeftoversOnly() async throws {
        let home = try makeHome()
        let base = home.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: base) }
        let apps = base.appendingPathComponent("Applications")
        // A different app happens to sit where the removed one probably lived.
        let lookalike = apps.appendingPathComponent("Gone.app/Contents/Info.plist")
        try write(lookalike)
        try container(home, "com.example.Gone")
        try write(home.appendingPathComponent("Library/Preferences/com.example.Gone.plist"))

        let removedApp = InstalledApp(
            name: "Gone", bundleFilename: "Gone", bundleIdentifier: "com.example.Gone", version: "—",
            bundleURL: apps.appendingPathComponent("Gone.app"), bundleSizeBytes: 0, lastUsedDate: nil,
            isAppStoreApp: false, teamIdentifier: nil, isRemoved: true
        )
        let finder = LeftoverFinder(homeDirectory: home.path, systemLibraryDirectory: base.appendingPathComponent("SysLib").path, packageReceiptProvider: NoReceipts())
        let leftovers = finder.findLeftovers(for: removedApp, allInstalledApps: [])
        #expect(Set(leftovers.map(\.kind)) == [.userContainer, .userPreferences])

        let runtime = DeletingRuntime()
        let report = try await UninstallerService().uninstall(
            plans: [UninstallSelectionPlan(app: removedApp, leftovers: leftovers)],
            homeDirectory: home.path,
            allowedApplicationRoots: [apps.path],
            systemLeftoverRoots: [],
            dryRun: false,
            logsDirectory: base.appendingPathComponent("Logs"),
            runtime: runtime
        )
        #expect(report.failedItems.isEmpty)
        #expect(report.uninstalledApps.map(\.id) == [removedApp.id])
        #expect(runtime.quitRequests.isEmpty)
        #expect(Set(runtime.recycled.map { ($0 as NSString).lastPathComponent }) == ["com.example.Gone", "com.example.Gone.plist"])
        #expect(FileManager.default.fileExists(atPath: lookalike.path))
    }
}
