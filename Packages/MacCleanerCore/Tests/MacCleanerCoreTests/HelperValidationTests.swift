import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

@Suite("Helper Validation & System Category Tests")
struct HelperValidationTests {
    private func makeFixture() throws -> (base: URL, sysLib: URL, varLog: URL, userTrash: URL) {
        let base = URL(filePath: "/tmp")
            .appendingPathComponent("MacCleanerHelperTest-\(UUID().uuidString)", isDirectory: true)
        let sysLib = base.appendingPathComponent("Library", isDirectory: true)
        let varLog = base.appendingPathComponent("private/var/log", isDirectory: true)
        let userTrash = base.appendingPathComponent("UserHome/.Trash", isDirectory: true)

        try FileManager.default.createDirectory(at: sysLib.appendingPathComponent("Caches"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sysLib.appendingPathComponent("Logs/DiagnosticReports"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sysLib.appendingPathComponent("LaunchDaemons"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sysLib.appendingPathComponent("PrivilegedHelperTools"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sysLib.appendingPathComponent("Application Support"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: varLog.appendingPathComponent("asl"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userTrash, withIntermediateDirectories: true)
        return (base, sysLib, varLog, userTrash)
    }

    private func writeData(_ url: URL, bytes: Int = 2048, modifiedDaysAgo: Double = 0, now: Date = Date()) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x22, count: bytes).write(to: url)
        if modifiedDaysAgo != 0 {
            let mtime = now.addingTimeInterval(-modifiedDaysAgo * 86_400)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }
    }

    @Test("HelperOperationValidator enforces allowlists, symlink escapes, and preserves cache directory roots")
    func validatorEnforcesAllowlistsAndPreservesRoots() throws {
        let (base, sysLib, varLog, _) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        let cachesDir = sysLib.appendingPathComponent("Caches/com.vendor.SysTool", isDirectory: true)
        let cacheItem = cachesDir.appendingPathComponent("blob.dat")
        try writeData(cacheItem, bytes: 4096)

        let outsideSecret = base.appendingPathComponent("Outside/secret.txt")
        try writeData(outsideSecret, bytes: 1024)

        let symlinkEscape = sysLib.appendingPathComponent("Caches/escape")
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideSecret.deletingLastPathComponent())

        let validator = HelperOperationValidator(
            cleanupRoots: [
                sysLib.appendingPathComponent("Caches").path,
                sysLib.appendingPathComponent("Logs").path,
                varLog.path
            ],
            uninstallerRoots: [
                sysLib.appendingPathComponent("LaunchDaemons").path,
                sysLib.appendingPathComponent("PrivilegedHelperTools").path,
                sysLib.appendingPathComponent("Application Support").path
            ],
            launchDaemonsRoot: sysLib.appendingPathComponent("LaunchDaemons").path
        )

        // sizeOfItems measures allowed items and rejects escapes
        let sizeReport = validator.sizeOfItems(paths: [cachesDir.path, symlinkEscape.path, outsideSecret.path])
        #expect(sizeReport.totalBytes > 0)
        #expect(sizeReport.skippedReasons[symlinkEscape.path] != nil)
        #expect(sizeReport.skippedReasons[outsideSecret.path] != nil)

        // removeContents clears contents without deleting cachesDir itself
        let dryRemove = validator.removeContents(ofAllowlistedDirectory: cachesDir.path, dryRun: true)
        #expect(dryRemove.allSatisfy { $0.status == .dryRun })
        #expect(FileManager.default.fileExists(atPath: cacheItem.path))

        let liveRemove = validator.removeContents(ofAllowlistedDirectory: cachesDir.path, dryRun: false)
        #expect(liveRemove.contains { $0.status == .deleted })
        #expect(FileManager.default.fileExists(atPath: cachesDir.path))
        #expect(!FileManager.default.fileExists(atPath: cacheItem.path))

        // removeItems skips outside and symlink escape paths
        let badRemove = validator.removeItems(paths: [outsideSecret.path, symlinkEscape.path], dryRun: false)
        #expect(badRemove.allSatisfy { $0.status == .skipped })
        #expect(FileManager.default.fileExists(atPath: outsideSecret.path))
    }

    @Test("HelperOperationValidator moves root items into user Trash with unique names and validates daemons & receipts")
    func validatorTrashMoveDaemonsAndReceipts() throws {
        let (base, sysLib, _, userTrash) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        let daemonPlist = sysLib.appendingPathComponent("LaunchDaemons/com.vendor.helper.plist")
        try writeData(daemonPlist, bytes: 512)
        // Pre-populate collision in user Trash
        try writeData(userTrash.appendingPathComponent("com.vendor.helper.plist"), bytes: 128)

        let validator = HelperOperationValidator(
            cleanupRoots: [sysLib.appendingPathComponent("Caches").path],
            uninstallerRoots: [
                sysLib.appendingPathComponent("LaunchDaemons").path,
                sysLib.appendingPathComponent("PrivilegedHelperTools").path
            ],
            launchDaemonsRoot: sysLib.appendingPathComponent("LaunchDaemons").path
        )

        // Bootout validation
        let validDaemon = try validator.validateBootoutLaunchDaemon(plistPath: daemonPlist.path)
        #expect(validDaemon == daemonPlist.path)

        let selfDaemonPlist = sysLib.appendingPathComponent("LaunchDaemons/\(AppConstants.helperPlistName)")
        try writeData(selfDaemonPlist, bytes: 256)
        #expect(throws: HelperValidationError.self) {
            try validator.validateBootoutLaunchDaemon(plistPath: selfDaemonPlist.path)
        }
        #expect(throws: Error.self) {
            try validator.validateBootoutLaunchDaemon(plistPath: sysLib.appendingPathComponent("LaunchDaemons/not-a-plist.txt").path)
        }

        // Package receipt ID validation
        #expect(try validator.validatePackageReceiptID("com.vendor.App.pkg") == "com.vendor.App.pkg")
        for badPkg in ["", "-rf", "../escape", "com.vendor/evil", "singleword", "com.vendor;rm"] {
            #expect(throws: HelperValidationError.self) {
                try validator.validatePackageReceiptID(badPkg)
            }
        }

        // moveToUserTrash collision handling (creates "com.vendor.helper 2.plist")
        let moveResult = validator.moveToUserTrash(
            path: daemonPlist.path,
            uid: getuid(),
            trashDirectoryOverride: userTrash.path,
            chownEnabled: false,
            dryRun: false
        )
        #expect(moveResult.first?.status == .trashed)
        let dest = try #require(moveResult.first?.destinationPath)
        #expect(dest.hasSuffix("com.vendor.helper 2.plist"))
        #expect(!FileManager.default.fileExists(atPath: daemonPlist.path))
        #expect(FileManager.default.fileExists(atPath: dest))
    }

    @Test("Scans system caches and system logs on fake system roots when helper is installed")
    func scansSystemCachesAndLogsWhenHelperInstalled() async throws {
        let (base, sysLib, varLog, _) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: base) }

        let now = Date()
        try writeData(sysLib.appendingPathComponent("Caches/com.vendor.daemon/c.bin"), bytes: 4096, modifiedDaysAgo: 1, now: now)
        try writeData(sysLib.appendingPathComponent("Logs/old-sys.log"), bytes: 2048, modifiedDaysAgo: 15, now: now)
        try writeData(sysLib.appendingPathComponent("Logs/fresh-sys.log"), bytes: 2048, modifiedDaysAgo: 1, now: now)
        try writeData(sysLib.appendingPathComponent("Logs/DiagnosticReports/kernel.panic"), bytes: 2048, modifiedDaysAgo: 0.2, now: now)
        try writeData(varLog.appendingPathComponent("system.log.0.gz"), bytes: 2048, modifiedDaysAgo: 2, now: now)
        try writeData(varLog.appendingPathComponent("install.log.0.bz2"), bytes: 2048, modifiedDaysAgo: 2, now: now)
        try writeData(varLog.appendingPathComponent("asl/2026.11.01.asl"), bytes: 2048, modifiedDaysAgo: 2, now: now)

        let env = CleanupEnvironment(
            homeDirectory: base.appendingPathComponent("UserHome").path,
            systemLibraryDirectory: sysLib.path,
            privateVarLogDirectory: varLog.path,
            darwinUserCacheDirectory: nil,
            scanMountedVolumeTrashes: false,
            now: now,
            settings: AppSettingsSnapshot(
                showDockIcon: true,
                skipRunningAppCaches: true,
                logAgeThresholdDays: 7,
                oldInstallerAgeThresholdDays: 30,
                exclusions: []
            ),
            runningApps: RunningAppSnapshot(),
            hasFullDiskAccess: true,
            helperStatus: .installed
        )

        let scanner = Scanner()
        let results = try await scanner.scan(categories: [.systemCaches, .systemLogs], environment: env)
        let sysCaches = try #require(results.first { $0.id == .systemCaches })
        let sysLogs = try #require(results.first { $0.id == .systemLogs })

        #expect(!sysCaches.accessState.isLocked)
        #expect(sysCaches.items.map(\.displayName) == ["com.vendor.daemon"])

        #expect(!sysLogs.accessState.isLocked)
        let logNames = Set(sysLogs.items.map(\.displayName))
        #expect(logNames == [
            "old-sys.log",
            "DiagnosticReports/kernel.panic",
            "system.log.0.gz",
            "install.log.0.bz2",
            "asl/2026.11.01.asl"
        ])
    }
}
