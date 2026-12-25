import Darwin
import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

private struct NoReceipts: PackageReceiptProviding {
    func allPackageIDs() -> [String] { [] }
}

private struct NoSimulators: SimctlProviding {
    func findUnavailableSimulators(homeDirectory: String) -> UnavailableSimulatorsSummary {
        UnavailableSimulatorsSummary(count: 0, estimatedBytes: 0)
    }
    func deleteUnavailableSimulators() throws -> Int { 0 }
}

private func makeBase(_ label: String) -> URL {
    URL(filePath: "/tmp").appendingPathComponent("MacCleaner\(label)-\(UUID().uuidString)", isDirectory: true)
}

private func writeFile(_ url: URL, bytes: Int = 4096) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: bytes).write(to: url)
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

private func environment(
    home: URL,
    runningApps: RunningAppSnapshot = RunningAppSnapshot(),
    exclusions: [ExclusionEntry] = [],
    skipRunning: Bool = true
) -> CleanupEnvironment {
    CleanupEnvironment(
        homeDirectory: home.path,
        darwinUserCacheDirectory: nil,
        scanMountedVolumeTrashes: false,
        settings: AppSettingsSnapshot(
            showDockIcon: true,
            skipRunningAppCaches: skipRunning,
            logAgeThresholdDays: 7,
            oldInstallerAgeThresholdDays: 30,
            exclusions: exclusions
        ),
        runningApps: runningApps,
        hasFullDiskAccess: true,
        helperStatus: .unavailableNoSigningIdentity,
        simctlProvider: NoSimulators(),
        environmentVariables: [:]
    )
}

private func cacheItem(_ url: URL) -> CleanupItem {
    CleanupItem(
        categoryID: .userCaches,
        displayName: url.lastPathComponent,
        path: url.path,
        sizeBytes: 4096,
        modifiedDate: nil,
        action: .permanentDeleteContents,
        bundleIdentifier: url.lastPathComponent,
        isSelected: true
    )
}

@Suite("Cleanup safety")
struct CleanupSafetyTests {
    @Test("The running-app snapshot sees every process of the user")
    @MainActor
    func snapshotCoversAllUserProcesses() throws {
        func names() -> Set<String> {
            Set(ProcessInspector.allProcesses().filter { $0.uid == getuid() }.map {
                URL(filePath: $0.executablePath).deletingPathExtension().lastPathComponent.lowercased()
            })
        }
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        defer { child.terminate() }

        let before = names()
        let snapshot = RunningAppSnapshot.current()
        // Processes that ran the whole time; others may come and go meanwhile.
        let stable = before.intersection(names())
        #expect(stable.contains("sleep"))
        #expect(stable.subtracting(snapshot.processNames).isEmpty)
    }

    @Test("An app opened after the scan keeps its cache")
    func appOpenedAfterScanIsSkipped() async throws {
        let base = makeBase("RunningAtClean")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        let open = home.appendingPathComponent("Library/Caches/com.example.Open")
        let closed = home.appendingPathComponent("Library/Caches/com.example.Closed")
        try writeFile(open.appendingPathComponent("data"))
        try writeFile(closed.appendingPathComponent("data"))

        let running = RunningAppSnapshot(bundleIdentifiers: ["com.example.Open"])
        let report = try await Cleaner().clean(
            items: [cacheItem(open), cacheItem(closed)],
            environment: environment(home: home, runningApps: running),
            dryRun: false,
            logsDirectory: base.appendingPathComponent("Logs")
        )
        #expect(exists(open.appendingPathComponent("data")))
        #expect(!exists(closed.appendingPathComponent("data")))
        #expect(report.skippedItems.map(\.path) == [open.path])
        #expect(try String(contentsOf: report.logFileURL, encoding: .utf8).contains("SKIPPED: \(open.path)"))

        // The setting still decides.
        _ = try await Cleaner().clean(
            items: [cacheItem(open)],
            environment: environment(home: home, runningApps: running, skipRunning: false),
            dryRun: false,
            logsDirectory: base.appendingPathComponent("Logs")
        )
        #expect(!exists(open.appendingPathComponent("data")))
    }

    @Test("Excluding a path inside a cache folder protects the whole folder")
    func nestedExclusionProtectsParent() async throws {
        let base = makeBase("Exclusion")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        let kept = home.appendingPathComponent("Library/Caches/com.example.Kept")
        let other = home.appendingPathComponent("Library/Caches/com.example.KeptNot")
        try writeFile(kept.appendingPathComponent("important/data"))
        try writeFile(other.appendingPathComponent("data"))

        let exclusion = ExclusionEntry(kind: .path, value: kept.appendingPathComponent("important").path)
        let env = environment(home: home, exclusions: [exclusion])
        let results = try await Scanner().scan(categories: [.userCaches], environment: env)
        #expect(results.first?.items.map(\.displayName) == ["com.example.KeptNot"])

        // Also when the exclusion was added after the scan.
        let report = try await Cleaner().clean(
            items: [cacheItem(kept)],
            environment: env,
            dryRun: false,
            logsDirectory: base.appendingPathComponent("Logs")
        )
        #expect(report.skippedItems.count == 1)
        #expect(exists(kept.appendingPathComponent("important/data")))
    }

    @Test("Path exclusions ignore case and the /private prefix")
    func exclusionPathForms() {
        let logs = ExclusionEntry(kind: .path, value: "/private/var/log/asl")
        #expect(logs.excludes(path: "/var/log/asl/today.asl", bundleID: nil))
        #expect(logs.excludes(path: "/private/var/log/ASL", bundleID: nil))
        #expect(!logs.excludes(path: "/private/var/log/aslmanager.log", bundleID: nil))

        let app = ExclusionEntry(kind: .bundleID, value: "com.example.App")
        #expect(app.excludes(path: "/x/com.example.app.helper", bundleID: nil))
        #expect(!app.excludes(path: "/x/com.example.Apple", bundleID: nil))
    }

    @Test("Bun, npx and Yarn Berry caches are found; the ones in use by projects start unchecked")
    func findsJavaScriptCaches() async throws {
        let base = makeBase("JSCaches")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        try writeFile(home.appendingPathComponent(".bun/install/cache/react@19/index.js"))
        try writeFile(home.appendingPathComponent(".npm/_npx/abc/package.json"))
        try writeFile(home.appendingPathComponent(".yarn/berry/cache/react.zip"))

        let results = try await Scanner().scan(categories: [.developerCaches], environment: environment(home: home))
        let items = try #require(results.first).items
        #expect(Set(items.map(\.displayName)) == ["Bun Cache", "npx Packages", "Yarn Global Cache (Berry)"])
        #expect(items.filter(\.isSelected).map(\.displayName) == ["Bun Cache"])
    }

    @Test("Cleaning never enters a volume mounted inside the folder")
    func skipsMountedVolumes() throws {
        let base = makeBase("Mount")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        let cache = home.appendingPathComponent("Library/Caches/com.example.Mounts")
        let mountPoint = cache.appendingPathComponent("volume")
        try writeFile(cache.appendingPathComponent("data"))
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let image = base.appendingPathComponent("disk.dmg").path
        let created = try ProcessRunner.run("/usr/bin/hdiutil", arguments: ["create", "-size", "4m", "-fs", "HFS+", "-volname", "MCTest", image])
        try #require(created.status == 0, "\(created.standardErrorText)")
        let attached = try ProcessRunner.run("/usr/bin/hdiutil", arguments: ["attach", image, "-nobrowse", "-mountpoint", mountPoint.path])
        try #require(attached.status == 0, "\(attached.standardErrorText)")
        defer { _ = try? ProcessRunner.run("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-force"]) }
        let onVolume = mountPoint.appendingPathComponent("precious.txt")
        try writeFile(onVolume)

        let policy = PathPolicy(homeDirectory: home.path)
        let context = PathValidationContext.cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
        let results = SafeFileOps.deleteSafely(path: cache.path, contentsOnly: true, policy: policy, context: context, dryRun: false)
        #expect(!exists(cache.appendingPathComponent("data")))
        #expect(exists(onVolume))
        #expect(results.contains { $0.status == .skipped && $0.path.hasSuffix("/volume") })

        // The mount point as the item itself.
        let direct = SafeFileOps.deleteSafely(path: mountPoint.path, contentsOnly: true, policy: policy, context: context, dryRun: false)
        #expect(direct.map(\.status) == [.skipped])
        #expect(exists(onVolume))
    }

    @Test("Changing owner skips hard-linked files and symlink targets")
    func changeOwnerSkipsHardLinks() throws {
        let base = makeBase("Owner")
        defer { try? FileManager.default.removeItem(at: base) }
        let tree = base.appendingPathComponent("Tree")
        let plain = tree.appendingPathComponent("sub/plain")
        let linked = tree.appendingPathComponent("sub/linked")
        let outside = base.appendingPathComponent("outside")
        try writeFile(plain)
        try writeFile(outside)
        try writeFile(base.appendingPathComponent("system"))
        try FileManager.default.linkItem(at: base.appendingPathComponent("system"), to: linked)
        try FileManager.default.createSymbolicLink(at: tree.appendingPathComponent("link"), withDestinationURL: outside)

        func group(_ url: URL) -> gid_t {
            var st = stat()
            return lstat(url.path, &st) == 0 ? st.st_gid : .max
        }
        // Files in /tmp start in its group (wheel); a user may move their own files to their primary group.
        let initial = group(plain)
        try #require(initial != getgid())
        SafeFileOps.changeOwner(atPath: tree.path, uid: getuid(), gid: getgid())
        #expect(group(tree) == getgid())
        #expect(group(plain) == getgid())
        #expect(group(linked) == initial)
        #expect(group(outside) == initial)
    }

    @Test("Update feeds can only point to web addresses")
    func feedLinksMustBeWeb() throws {
        let feed = """
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
        <sparkle:releaseNotesLink>file:///Applications/Calculator.app</sparkle:releaseNotesLink>
        <enclosure url="custom-scheme://run" sparkle:version="2" sparkle:shortVersionString="2.0"/>
        </item></channel></rss>
        """
        let item = try #require(AppcastParser.parse(Data(feed.utf8)).first)
        #expect(item.releaseNotesURL == nil)
        #expect(item.downloadURL == nil)
    }

    @Test("A tool that hangs is stopped at the timeout")
    func processTimeout() throws {
        let start = Date()
        let output = try ProcessRunner.run("/bin/sleep", arguments: ["30"], timeout: 0.5)
        #expect(output.status != 0)
        #expect(Date().timeIntervalSince(start) < 15)
        #expect(try ProcessRunner.run("/bin/echo", arguments: ["ok"], timeout: 30).standardOutputText == "ok\n")
    }
}

@Suite("Leftovers of apps with related bundle IDs")
struct SiblingAppTests {
    private func makeApp(in folder: URL, name: String, bundleID: String) throws {
        let contents = folder.appendingPathComponent("\(name).app/Contents")
        try writeFile(contents.appendingPathComponent("MacOS/\(name)"))
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID, "CFBundleName": name, "CFBundleExecutable": name, "CFBundlePackageType": "APPL"
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    @Test("Uninstalling an app leaves the data of an installed app that extends its bundle ID")
    func keepsSiblingData() async throws {
        let base = makeBase("Sibling")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        let apps = home.appendingPathComponent("Applications")
        try makeApp(in: apps, name: "Browser", bundleID: "com.vendor.Browser")
        try makeApp(in: apps, name: "Browser Canary", bundleID: "com.vendor.Browser.canary")
        for id in ["com.vendor.Browser", "com.vendor.Browser.helper", "com.vendor.Browser.canary", "com.vendor.Browser.canary.helper"] {
            try writeFile(home.appendingPathComponent("Library/Containers/\(id)/data"))
            try writeFile(home.appendingPathComponent("Library/LaunchAgents/\(id).plist"))
        }

        let installed = await AppInventory(applicationRoots: [apps.path], useSpotlight: false).discoverApplications()
        let finder = LeftoverFinder(homeDirectory: home.path, packageReceiptProvider: NoReceipts())
        func names(_ bundleID: String, installed: [InstalledApp]) throws -> Set<String> {
            let app = try #require(installed.first { $0.bundleIdentifier == bundleID })
            return Set(finder.findLeftovers(for: app, allInstalledApps: installed)
                .filter { $0.kind == .userContainer || $0.kind == .userLaunchAgent }
                .map { ($0.path as NSString).lastPathComponent })
        }

        #expect(try names("com.vendor.Browser", installed: installed) == [
            "com.vendor.Browser", "com.vendor.Browser.helper", "com.vendor.Browser.plist", "com.vendor.Browser.helper.plist"
        ])
        #expect(try names("com.vendor.Browser.canary", installed: installed) == [
            "com.vendor.Browser.canary", "com.vendor.Browser.canary.helper",
            "com.vendor.Browser.canary.plist", "com.vendor.Browser.canary.helper.plist"
        ])
    }
}
