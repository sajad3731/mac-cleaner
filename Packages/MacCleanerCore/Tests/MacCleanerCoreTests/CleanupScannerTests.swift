import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

private struct StubSimctlProvider: SimctlProviding {
    let summary: UnavailableSimulatorsSummary

    func findUnavailableSimulators(homeDirectory: String) -> UnavailableSimulatorsSummary {
        summary
    }

    func deleteUnavailableSimulators() throws -> Int {
        summary.count
    }
}

@Suite("Cleanup Scanner & Rule Matching Tests")
struct CleanupScannerTests {
    private func createFakeHome() throws -> (home: URL, tempCache: URL) {
        let base = URL(filePath: "/tmp")
            .appendingPathComponent("MacCleanerScanTest-\(UUID().uuidString)", isDirectory: true)
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let tempCache = base.appendingPathComponent("DarwinUserCache", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempCache, withIntermediateDirectories: true)
        return (home, tempCache)
    }

    private func writeFile(at url: URL, size: Int, modifiedDaysAgo daysAgo: Double, now: Date) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(repeating: 0x41, count: size)
        try data.write(to: url)
        let mtime = now.addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    }

    @Test("Matches user categories accurately on a fake home directory")
    func scansFakeHomeCategories() async throws {
        let (home, tempCache) = try createFakeHome()
        defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }

        let now = Date()

        // User caches: idle, running, self, excluded, symlink escape
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.example.IdleApp/data.bin"), size: 4096, modifiedDaysAgo: 1, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.example.RunningApp/data.bin"), size: 4096, modifiedDaysAgo: 1, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.sajad.MacCleaner/self.bin"), size: 4096, modifiedDaysAgo: 1, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.example.Excluded/keep.bin"), size: 4096, modifiedDaysAgo: 1, now: now)

        let outsideTarget = home.appendingPathComponent("Outside/secret.bin")
        try writeFile(at: outsideTarget, size: 8192, modifiedDaysAgo: 1, now: now)
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("Library/Caches/com.example.Symlink"),
            withDestinationURL: outsideTarget.deletingLastPathComponent()
        )

        // User logs: old, fresh, DiagnosticReports, MacCleaner self logs
        try writeFile(at: home.appendingPathComponent("Library/Logs/old.log"), size: 4096, modifiedDaysAgo: 10, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Logs/fresh.log"), size: 4096, modifiedDaysAgo: 2, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Logs/MacCleaner/2026-01-01.log"), size: 4096, modifiedDaysAgo: 30, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Logs/DiagnosticReports/app.ips"), size: 4096, modifiedDaysAgo: 0.5, now: now)

        // Temporary caches (3+ days old)
        let oldTempDir = tempCache.appendingPathComponent("old-temp", isDirectory: true)
        try writeFile(at: oldTempDir.appendingPathComponent("blob"), size: 4096, modifiedDaysAgo: 5, now: now)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-5 * 86_400)],
            ofItemAtPath: oldTempDir.path
        )
        try writeFile(at: tempCache.appendingPathComponent("fresh-temp/blob"), size: 4096, modifiedDaysAgo: 1, now: now)

        // Xcode junk + Archives
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/Demo-123/build.o"), size: 4096, modifiedDaysAgo: 1, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/iOS DeviceSupport/17.5 (21F79)/Symbols"), size: 4096, modifiedDaysAgo: 20, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/iOS DeviceSupport/18.1 (22B83)/Symbols"), size: 4096, modifiedDaysAgo: 5, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Developer/CoreSimulator/Caches/dyld.bin"), size: 4096, modifiedDaysAgo: 2, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Developer/Xcode/Archives/2026-11-01/App.xcarchive"), size: 4096, modifiedDaysAgo: 10, now: now)

        // Developer caches (only existing)
        try writeFile(at: home.appendingPathComponent(".npm/_cacache/index-v5"), size: 4096, modifiedDaysAgo: 1, now: now)
        try writeFile(at: home.appendingPathComponent("Library/Caches/Homebrew/pkg.tar.gz"), size: 4096, modifiedDaysAgo: 1, now: now)

        // Mail downloads
        try writeFile(at: home.appendingPathComponent("Library/Containers/com.apple.mail/Data/Library/Mail Downloads/attach.pdf"), size: 4096, modifiedDaysAgo: 2, now: now)

        // Old installers
        try writeFile(at: home.appendingPathComponent("Downloads/Tool-40d.dmg"), size: 4096, modifiedDaysAgo: 40, now: now)
        try writeFile(at: home.appendingPathComponent("Downloads/Tool-5d.dmg"), size: 4096, modifiedDaysAgo: 5, now: now)
        try writeFile(at: home.appendingPathComponent("Downloads/Installer-40d.zip"), size: 4096, modifiedDaysAgo: 40, now: now)
        try writeFile(at: home.appendingPathComponent("Downloads/Notes-40d.zip"), size: 4096, modifiedDaysAgo: 40, now: now)

        // Trash
        try writeFile(at: home.appendingPathComponent(".Trash/discarded.txt"), size: 4096, modifiedDaysAgo: 1, now: now)

        let settings = AppSettingsSnapshot(
            showDockIcon: true,
            skipRunningAppCaches: true,
            logAgeThresholdDays: 7,
            oldInstallerAgeThresholdDays: 30,
            exclusions: [ExclusionEntry(kind: .bundleID, value: "com.example.Excluded")]
        )

        let env = CleanupEnvironment(
            homeDirectory: home.path,
            darwinUserCacheDirectory: tempCache.path,
            scanMountedVolumeTrashes: false,
            uid: getuid(),
            now: now,
            settings: settings,
            runningApps: RunningAppSnapshot(bundleIdentifiers: ["com.example.RunningApp"]),
            hasFullDiskAccess: true,
            helperStatus: .unavailableNoSigningIdentity,
            simctlProvider: StubSimctlProvider(summary: UnavailableSimulatorsSummary(count: 2, estimatedBytes: 8192)),
            zipInstallerInspector: { path in
                path.hasSuffix("Installer-40d.zip")
            },
            environmentVariables: [:]
        )

        let scanner = Scanner()
        let results = try await scanner.scan(environment: env)
        let byID = Dictionary(uniqueKeysWithValues: results.map { ($0.id, $0) })

        // User caches: only IdleApp
        let userCaches = try #require(byID[.userCaches])
        #expect(userCaches.items.map(\.displayName) == ["com.example.IdleApp"])
        #expect(userCaches.defaultChecked == true)

        // User logs: old.log and DiagnosticReports/app.ips
        let userLogs = try #require(byID[.userLogs])
        let logNames = Set(userLogs.items.map(\.displayName))
        #expect(logNames == ["old.log", "DiagnosticReports/app.ips"])

        // Temp caches: only old-temp, default unchecked
        let tempCaches = try #require(byID[.temporaryCaches])
        #expect(tempCaches.items.map(\.displayName) == ["old-temp"])
        #expect(tempCaches.items.allSatisfy { !$0.isSelected })

        // Xcode junk: DerivedData, 17.5 DeviceSupport (newest 18.1 kept), CoreSimulator cache, Unavailable Simulators
        let xcodeJunk = try #require(byID[.xcodeJunk])
        let xcodeNames = Set(xcodeJunk.items.map(\.displayName))
        #expect(xcodeNames.contains("DerivedData/Demo-123"))
        #expect(xcodeNames.contains("iOS DeviceSupport/17.5 (21F79)"))
        #expect(!xcodeNames.contains("iOS DeviceSupport/18.1 (22B83)"))
        #expect(xcodeNames.contains("CoreSimulator/dyld.bin"))
        #expect(xcodeNames.contains("Unavailable Simulators (2)"))

        // Xcode Archives separate & default off
        let archives = try #require(byID[.xcodeArchives])
        #expect(archives.items.count == 1)
        #expect(archives.items.allSatisfy { !$0.isSelected })

        // Developer caches: only npm and Homebrew
        let devCaches = try #require(byID[.developerCaches])
        let devNames = Set(devCaches.items.map(\.displayName))
        #expect(devNames == ["npm Cache", "Homebrew Cache"])

        // Mail Downloads
        let mail = try #require(byID[.mailDownloads])
        #expect(mail.items.map(\.displayName) == ["attach.pdf"])

        // Old installers: Tool-40d.dmg and Installer-40d.zip, default off
        let installers = try #require(byID[.oldInstallers])
        let installerNames = Set(installers.items.map(\.displayName))
        #expect(installerNames == ["Tool-40d.dmg", "Installer-40d.zip"])
        #expect(installers.items.allSatisfy { !$0.isSelected })

        // Trash
        let trash = try #require(byID[.trash])
        #expect(trash.items.map(\.displayName) == ["discarded.txt"])

        // System categories locked when unsigned
        let sysCaches = try #require(byID[.systemCaches])
        #expect(sysCaches.accessState.isLocked)
    }
}
