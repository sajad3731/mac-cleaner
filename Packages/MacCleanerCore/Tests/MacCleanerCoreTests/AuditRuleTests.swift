import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

private struct StubConnectedDevices: ConnectedDeviceProviding {
    let versions: Set<String>
    func connectedOSVersions() -> Set<String> { versions }
}

private struct NoSimctl: SimctlProviding {
    func findUnavailableSimulators(homeDirectory: String) -> UnavailableSimulatorsSummary {
        UnavailableSimulatorsSummary(count: 0, estimatedBytes: 0)
    }
    func deleteUnavailableSimulators() throws -> Int { 0 }
}

private struct NoReceipts: PackageReceiptProviding {
    func allPackageIDs() -> [String] { [] }
}

@Suite("Dry-Run Audit Rule & Safety Tests")
struct AuditRuleTests {
    private func makeBase(_ label: String) throws -> URL {
        let base = URL(filePath: "/tmp")
            .appendingPathComponent("MacCleanerAudit-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func writeFile(at url: URL, bytes: Int = 4096, modifiedDaysAgo: Double = 0, now: Date = Date()) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: url)
        let mtime = now.addingTimeInterval(-modifiedDaysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    }

    private func makeSettings() -> AppSettingsSnapshot {
        AppSettingsSnapshot(
            showDockIcon: true,
            skipRunningAppCaches: true,
            logAgeThresholdDays: 7,
            oldInstallerAgeThresholdDays: 30,
            exclusions: []
        )
    }

    @Test("PathPolicy blocks ~/Library/Safari and SafeBrowsing profile locations")
    func blocksSafariProfileData() throws {
        let base = try makeBase("Safari")
        defer { try? FileManager.default.removeItem(at: base) }

        let policy = PathPolicy(homeDirectory: base.path)
        let roots = ["/", base.path]
        #expect(throws: PathValidationError.self) {
            try policy.validate(path: "\(base.path)/Library/Safari/Bookmarks.plist", context: .cleanupOrLeftover(allowedRoots: roots))
        }
        #expect(throws: PathValidationError.self) {
            try policy.validate(path: "\(base.path)/Library/Safari/SafeBrowsing/SafeBrowsing.db", context: .cleanupOrLeftover(allowedRoots: roots))
        }
    }

    @Test("Excludes CloudKit, nsurlsessiond, HomeKit, Safari SafeBrowsing, GeoServices, and Apple daemon caches")
    func excludesRiskyAppleAndSystemCaches() async throws {
        let base = try makeBase("AppleCaches")
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let tempCache = base.appendingPathComponent("TempCache", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let now = Date()
        let protectedCaches = [
            "CloudKit/assets.db",
            "com.apple.nsurlsessiond/Downloads/task.bin",
            "com.apple.HomeKit/home.sqlite",
            "com.apple.Safari/Cache.db",
            "com.apple.Safari.SafeBrowsing/SafeBrowsing.db",
            "GeoServices/RegionalResources/tiles.pbd",
            "com.apple.akd/Cache.db",
            "com.apple.remindd/Cache.db",
            "com.apple.appstoreagent/storeSystem.db",
            "com.apple.cache_delete/CDPurgeStats",
            "com.apple.chrono/snapshot-cache/widget"
        ]
        for rel in protectedCaches {
            try writeFile(at: home.appendingPathComponent("Library/Caches/\(rel)"), now: now)
        }
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.example.SafeThirdParty/cache.bin"), now: now)

        try writeFile(at: tempCache.appendingPathComponent("com.apple.Safari.SafeBrowsing/db"), modifiedDaysAgo: 10, now: now)
        try writeFile(at: tempCache.appendingPathComponent("old-thirdparty-temp/blob"), modifiedDaysAgo: 10, now: now)

        let env = CleanupEnvironment(
            homeDirectory: home.path,
            darwinUserCacheDirectory: tempCache.path,
            scanMountedVolumeTrashes: false,
            now: now,
            settings: makeSettings(),
            runningApps: RunningAppSnapshot(),
            hasFullDiskAccess: true,
            helperStatus: .unavailableNoSigningIdentity,
            simctlProvider: NoSimctl(),
            connectedDeviceProvider: StubConnectedDevices(versions: [])
        )

        let results = try await Scanner().scan(categories: [.userCaches, .temporaryCaches], environment: env)
        let userCaches = try #require(results.first { $0.id == .userCaches })
        let tempCaches = try #require(results.first { $0.id == .temporaryCaches })

        #expect(userCaches.items.map(\.displayName) == ["com.example.SafeThirdParty"])
        #expect(tempCaches.items.map(\.displayName) == ["old-thirdparty-temp"])
    }

    @Test("Skips ShipIt updater caches, extension parent caches, and active CLI caches of running apps")
    func skipsRunningAppUpdatersAndExtensions() async throws {
        let base = try makeBase("RunningMatches")
        let home = base.appendingPathComponent("Home", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let now = Date()
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.anthropic.claudefordesktop.ShipIt/update.zip"), now: now)
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.macpaw.CleanMyMac5/cache.bin"), now: now)
        try writeFile(at: home.appendingPathComponent("Library/Caches/claude-cli-nodejs/session.json"), now: now)
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.example.ClosedApp/cache.bin"), now: now)

        let running = RunningAppSnapshot(
            bundleIdentifiers: [
                "com.anthropic.claudefordesktop",
                "com.macpaw.CleanMyMac5.FinderSyncExtension"
            ],
            appNames: ["Claude"],
            processNames: ["claude"]
        )

        let env = CleanupEnvironment(
            homeDirectory: home.path,
            darwinUserCacheDirectory: nil,
            scanMountedVolumeTrashes: false,
            now: now,
            settings: makeSettings(),
            runningApps: running,
            hasFullDiskAccess: true,
            helperStatus: .unavailableNoSigningIdentity,
            simctlProvider: NoSimctl(),
            connectedDeviceProvider: StubConnectedDevices(versions: [])
        )

        let results = try await Scanner().scan(categories: [.userCaches], environment: env)
        let userCaches = try #require(results.first)
        #expect(userCaches.items.map(\.displayName) == ["com.example.ClosedApp"])
    }

    @Test("Marks heavy runtime caches and pnpm Store unchecked by default")
    func marksHeavyRuntimeCachesAndPnpmStoreUnchecked() async throws {
        let base = try makeBase("UncheckedDefaults")
        let home = base.appendingPathComponent("Home", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let now = Date()
        let runtimeCaches = [
            "ms-playwright/chromium-1200/chrome",
            "copilot/pkg/bin",
            "github-copilot-sdk/cli/runtime",
            "github-copilot-git-2.56.1/bin/git",
            "copilot-desktop-gh-2.103.3/gh",
            "android-cache-cleaner-tools/jdk.tar.gz"
        ]
        for rel in runtimeCaches {
            try writeFile(at: home.appendingPathComponent("Library/Caches/\(rel)"), now: now)
        }
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.example.RegularCache/data.bin"), now: now)
        try writeFile(at: home.appendingPathComponent("Library/pnpm/store/v10/index"), now: now)
        try writeFile(at: home.appendingPathComponent("Library/Caches/pnpm/dlx/item"), now: now)
        try writeFile(at: home.appendingPathComponent(".npm/_cacache/tarball"), now: now)

        let env = CleanupEnvironment(
            homeDirectory: home.path,
            darwinUserCacheDirectory: nil,
            scanMountedVolumeTrashes: false,
            now: now,
            settings: makeSettings(),
            runningApps: RunningAppSnapshot(),
            hasFullDiskAccess: true,
            helperStatus: .unavailableNoSigningIdentity,
            simctlProvider: NoSimctl(),
            connectedDeviceProvider: StubConnectedDevices(versions: [])
        )

        let results = try await Scanner().scan(categories: [.userCaches, .developerCaches], environment: env)
        let userCaches = try #require(results.first { $0.id == .userCaches })
        let devCaches = try #require(results.first { $0.id == .developerCaches })

        let selectedUser = userCaches.items.filter(\.isSelected).map(\.displayName)
        let unselectedUser = Set(userCaches.items.filter { !$0.isSelected }.map(\.displayName))
        #expect(selectedUser == ["com.example.RegularCache"])
        #expect(unselectedUser == [
            "ms-playwright",
            "copilot",
            "github-copilot-sdk",
            "github-copilot-git-2.56.1",
            "copilot-desktop-gh-2.103.3",
            "android-cache-cleaner-tools"
        ])

        let pnpmStore = try #require(devCaches.items.first { $0.displayName == "pnpm Store" })
        let pnpmCache = try #require(devCaches.items.first { $0.displayName == "pnpm Cache" })
        let npmCache = try #require(devCaches.items.first { $0.displayName == "npm Cache" })
        #expect(pnpmStore.isSelected == false)
        #expect(pnpmCache.isSelected == true)
        #expect(npmCache.isSelected == true)
    }

    @Test("User Logs uses newest contained file mtime instead of stale top-level folder mtime")
    func userLogsChecksContainedFileTimestamps() async throws {
        let base = try makeBase("LogsNewest")
        let home = base.appendingPathComponent("Home", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let now = Date()
        let activeLogDir = home.appendingPathComponent("Library/Logs/ActiveApp", isDirectory: true)
        try writeFile(at: activeLogDir.appendingPathComponent("main.log"), modifiedDaysAgo: 0.1, now: now)
        // Simulate UNIX/APFS directory mtime remaining older than the files written inside it.
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-30 * 86_400)],
            ofItemAtPath: activeLogDir.path
        )

        let staleLogDir = home.appendingPathComponent("Library/Logs/StaleApp", isDirectory: true)
        try writeFile(at: staleLogDir.appendingPathComponent("old.log"), modifiedDaysAgo: 20, now: now)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-20 * 86_400)],
            ofItemAtPath: staleLogDir.path
        )

        let env = CleanupEnvironment(
            homeDirectory: home.path,
            darwinUserCacheDirectory: nil,
            scanMountedVolumeTrashes: false,
            now: now,
            settings: makeSettings(),
            runningApps: RunningAppSnapshot(),
            hasFullDiskAccess: true,
            helperStatus: .unavailableNoSigningIdentity,
            simctlProvider: NoSimctl(),
            connectedDeviceProvider: StubConnectedDevices(versions: [])
        )

        let results = try await Scanner().scan(categories: [.userLogs], environment: env)
        let userLogs = try #require(results.first)
        #expect(userLogs.items.map(\.displayName) == ["StaleApp"])
    }

    @Test("Xcode Junk protects active DerivedData while Xcode runs and DeviceSupport for connected iOS version")
    func protectsActiveDerivedDataAndConnectedDeviceSupport() async throws {
        let base = try makeBase("Xcode")
        let home = base.appendingPathComponent("Home", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let now = Date()
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/OpenProject-aaa/Build/app.o"), modifiedDaysAgo: 0.02, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/ModuleCache.noindex/cache.pcm"), modifiedDaysAgo: 5, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/OldProject-bbb/Build/app.o"), modifiedDaysAgo: 10, now: now)

        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/iOS DeviceSupport/17.5 (21F79)/Symbols"), modifiedDaysAgo: 60, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/iOS DeviceSupport/18.0 (22A335)/Symbols"), modifiedDaysAgo: 30, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/iOS DeviceSupport/18.1 (22B83)/Symbols"), modifiedDaysAgo: 5, now: now)

        let env = CleanupEnvironment(
            homeDirectory: home.path,
            darwinUserCacheDirectory: nil,
            scanMountedVolumeTrashes: false,
            now: now,
            settings: makeSettings(),
            runningApps: RunningAppSnapshot(bundleIdentifiers: ["com.apple.dt.Xcode"]),
            hasFullDiskAccess: true,
            helperStatus: .unavailableNoSigningIdentity,
            simctlProvider: NoSimctl(),
            connectedDeviceProvider: StubConnectedDevices(versions: ["17.5.1"])
        )

        let results = try await Scanner().scan(categories: [.xcodeJunk], environment: env)
        let xcodeJunk = try #require(results.first)

        let openProj = try #require(xcodeJunk.items.first { $0.displayName == "DerivedData/OpenProject-aaa" })
        let moduleCache = try #require(xcodeJunk.items.first { $0.displayName == "DerivedData/ModuleCache.noindex" })
        let oldProj = try #require(xcodeJunk.items.first { $0.displayName == "DerivedData/OldProject-bbb" })
        #expect(openProj.isSelected == false)
        #expect(moduleCache.isSelected == false)
        #expect(oldProj.isSelected == true)

        let deviceSupportNames = xcodeJunk.items
            .filter { $0.displayName.hasPrefix("iOS DeviceSupport/") }
            .map(\.displayName)
        #expect(deviceSupportNames == ["iOS DeviceSupport/18.0 (22A335)"])
    }

    @Test("LeftoverFinder ignores other installed apps' Group Containers even when re-signed without team ID")
    func excludesOtherAppsGroupContainers() throws {
        let base = try makeBase("GroupContainers")
        let home = base.appendingPathComponent("Home", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let unarchiver = InstalledApp(
            name: "The Unarchiver",
            bundleFilename: "The Unarchiver",
            bundleIdentifier: "com.macpaw.site.theunarchiver",
            version: "4.3.8",
            bundleURL: URL(filePath: "/Applications/The Unarchiver.app"),
            bundleSizeBytes: 1024,
            lastUsedDate: nil,
            isAppStoreApp: false,
            teamIdentifier: "S8EX82NJP6"
        )
        let reSignedSibling = InstalledApp(
            name: "CleanMyMac_5",
            bundleFilename: "CleanMyMac_5",
            bundleIdentifier: "com.macpaw.CleanMyMac5",
            version: "5.0.0",
            bundleURL: URL(filePath: "/Applications/CleanMyMac_5.app"),
            bundleSizeBytes: 2048,
            lastUsedDate: nil,
            isAppStoreApp: false,
            teamIdentifier: nil,
            entitlementTeamIdentifier: "S8EX82NJP6",
            applicationGroups: [
                "S8EX82NJP6.com.macpaw.CleanMyMac5",
                "S8EX82NJP6.com.macpaw.CleanMyMac4"
            ]
        )

        try writeFile(at: home.appendingPathComponent("Library/HTTPStorages/com.macpaw.site.theunarchiver.binarycookies"))
        try writeFile(at: home.appendingPathComponent("Library/Group Containers/S8EX82NJP6.com.macpaw.CleanMyMac5/data.db"))
        try writeFile(at: home.appendingPathComponent("Library/Group Containers/S8EX82NJP6.com.macpaw.CleanMyMac4/data.db"))

        let finder = LeftoverFinder(homeDirectory: home.path, packageReceiptProvider: NoReceipts())
        let leftovers = finder.findLeftovers(for: unarchiver, allInstalledApps: [unarchiver, reSignedSibling])

        #expect(!leftovers.contains { $0.path.contains("CleanMyMac") })
        let cookies = try #require(leftovers.first { $0.path.hasSuffix("HTTPStorages/com.macpaw.site.theunarchiver.binarycookies") })
        #expect(cookies.confidence == .high && cookies.isSelected == true)
    }
}
