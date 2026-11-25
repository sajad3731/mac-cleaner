import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

@Suite("Cleaner Dry-Run & Safe Deletion Tests")
struct CleanerDryRunTests {
    private func createFixture() throws -> (base: URL, home: URL, logs: URL) {
        let base = URL(filePath: "/tmp")
            .appendingPathComponent("MacCleanerCleanTest-\(UUID().uuidString)", isDirectory: true)
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let logs = base.appendingPathComponent("Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return (base, home, logs)
    }

    @Test("Dry-run logs planned deletions without removing any files")
    func dryRunLeavesFilesUntouchedAndWritesLog() async throws {
        let (base, home, logs) = try createFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        let cacheDir = home.appendingPathComponent("Library/Caches/com.example.App", isDirectory: true)
        let cacheFile = cacheDir.appendingPathComponent("item.bin")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try Data(repeating: 0x55, count: 8192).write(to: cacheFile)

        let env = CleanupEnvironment(
            homeDirectory: home.path,
            darwinUserCacheDirectory: nil,
            scanMountedVolumeTrashes: false,
            settings: AppSettingsSnapshot(
                showDockIcon: true,
                skipRunningAppCaches: true,
                logAgeThresholdDays: 7,
                oldInstallerAgeThresholdDays: 30,
                exclusions: []
            ),
            runningApps: RunningAppSnapshot(),
            hasFullDiskAccess: true,
            helperStatus: .unavailableNoSigningIdentity
        )

        let item = CleanupItem(
            categoryID: .userCaches,
            displayName: "com.example.App",
            path: cacheDir.path,
            sizeBytes: 8192,
            modifiedDate: Date(),
            action: .permanentDeleteContents,
            isSelected: true
        )

        let cleaner = Cleaner()
        let report = try await cleaner.clean(
            items: [item],
            environment: env,
            dryRun: true,
            logsDirectory: logs
        )

        #expect(report.isDryRun == true)
        #expect(report.cleanedCount == 1)
        #expect(report.freedBytes > 0)
        #expect(report.skippedItems.isEmpty)
        #expect(FileManager.default.fileExists(atPath: cacheFile.path))

        let logContents = try String(contentsOf: report.logFileURL, encoding: .utf8)
        #expect(logContents.contains("[DRY-RUN] DELETED: \(cacheDir.path)"))
        #expect(logContents.contains("SUMMARY:"))
    }

    @Test("Live cleanup inside temp fixture deletes cache contents while preserving root directory and reports skipped escapes")
    func liveCleanupPreservesCacheRootAndSkipsUnsafeItems() async throws {
        let (base, home, logs) = try createFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        let cacheDir = home.appendingPathComponent("Library/Caches/com.example.App", isDirectory: true)
        let cacheNested = cacheDir.appendingPathComponent("sub/item.bin")
        try FileManager.default.createDirectory(at: cacheNested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x77, count: 4096).write(to: cacheNested)

        let logFile = home.appendingPathComponent("Library/Logs/old.log")
        try FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old log".utf8).write(to: logFile)

        let outsideSecret = base.appendingPathComponent("OutsideSecret.txt")
        try Data("keep".utf8).write(to: outsideSecret)

        let env = CleanupEnvironment(
            homeDirectory: home.path,
            darwinUserCacheDirectory: nil,
            scanMountedVolumeTrashes: false,
            settings: AppSettingsSnapshot(
                showDockIcon: true,
                skipRunningAppCaches: true,
                logAgeThresholdDays: 7,
                oldInstallerAgeThresholdDays: 30,
                exclusions: []
            ),
            runningApps: RunningAppSnapshot(),
            hasFullDiskAccess: true,
            helperStatus: .unavailableNoSigningIdentity
        )

        let items = [
            CleanupItem(
                categoryID: .userCaches,
                displayName: "com.example.App",
                path: cacheDir.path,
                sizeBytes: 4096,
                modifiedDate: Date(),
                action: .permanentDeleteContents,
                isSelected: true
            ),
            CleanupItem(
                categoryID: .userLogs,
                displayName: "old.log",
                path: logFile.path,
                sizeBytes: 512,
                modifiedDate: Date(),
                action: .permanentDelete,
                isSelected: true
            ),
            CleanupItem(
                categoryID: .userCaches,
                displayName: "TamperedOutside",
                path: outsideSecret.path,
                sizeBytes: 4,
                modifiedDate: Date(),
                action: .permanentDelete,
                isSelected: true
            )
        ]

        let cleaner = Cleaner()
        let report = try await cleaner.clean(
            items: items,
            environment: env,
            dryRun: false,
            logsDirectory: logs
        )

        // Cache directory itself MUST remain, while its nested contents are deleted.
        #expect(FileManager.default.fileExists(atPath: cacheDir.path))
        #expect(!FileManager.default.fileExists(atPath: cacheNested.path))
        #expect(!FileManager.default.fileExists(atPath: logFile.path))

        // Unsafe outside file MUST NOT be deleted and MUST be reported as skipped.
        #expect(FileManager.default.fileExists(atPath: outsideSecret.path))
        #expect(report.skippedItems.count == 1)
        #expect(report.skippedItems.first?.path == outsideSecret.path)

        let logContents = try String(contentsOf: report.logFileURL, encoding: .utf8)
        #expect(logContents.contains("SKIPPED: \(outsideSecret.path)"))
    }
}
