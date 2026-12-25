import Foundation
@testable import MacCleanerCore
import MacCleanerShared
import Testing

@Suite("Trash Bins")
struct TrashBinsTests {
    private func makeHome() throws -> URL {
        let url = URL(filePath: "/private/tmp")
            .appendingPathComponent("MacCleanerTrashBins-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent(".Trash"), withIntermediateDirectories: true)
        return url
    }

    private func environment(home: URL) -> CleanupEnvironment {
        CleanupEnvironment(
            homeDirectory: home.path,
            scanMountedVolumeTrashes: false,
            settings: AppSettingsSnapshot(showDockIcon: true, skipRunningAppCaches: true, logAgeThresholdDays: 7, oldInstallerAgeThresholdDays: 30, exclusions: []),
            runningApps: RunningAppSnapshot(bundleIdentifiers: []),
            hasFullDiskAccess: true,
            helperStatus: .notInstalled
        )
    }

    @Test func listsHomeTrashItemsLargestFirstAndSkipsSymlinks() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trash = home.appendingPathComponent(".Trash")
        try Data(repeating: 1, count: 10).write(to: trash.appendingPathComponent("small.txt"))
        try FileManager.default.createDirectory(at: trash.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 200_000).write(to: trash.appendingPathComponent("Folder/big.bin"))
        try Data().write(to: trash.appendingPathComponent(".DS_Store"))
        try FileManager.default.createSymbolicLink(atPath: trash.appendingPathComponent("link").path, withDestinationPath: "/etc")

        let bins = TrashBinScanner.scan(environment: environment(home: home))
        #expect(bins.count == 1)
        let bin = try #require(bins.first)
        #expect(bin.kind == .home && bin.isReadable && bin.name == "Trash")
        #expect(bin.items.map(\.displayName) == ["Folder", "small.txt"])
        #expect(bin.items.allSatisfy { $0.categoryID == .trash && $0.action == .emptyTrash })
        #expect(bin.totalBytes >= 200_000)
    }

    @Test func unreadableTrashIsFlagged() throws {
        let home = try makeHome()
        let trash = home.appendingPathComponent(".Trash")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: trash.path)
            try? FileManager.default.removeItem(at: home)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: trash.path)
        guard getuid() != 0 else { return }
        let bin = try #require(TrashBinScanner.scan(environment: environment(home: home)).first)
        #expect(!bin.isReadable)
        #expect(bin.items.isEmpty)
    }

    @Test func cleanupLocksTrashOnlyWhenAccessIsDenied() throws {
        let home = try makeHome()
        let trash = home.appendingPathComponent(".Trash")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: trash.path)
            try? FileManager.default.removeItem(at: home)
        }
        let env = environment(home: home)
        func scan() -> CleanupCategoryResult { CleanupRuleEvaluator.evaluate(categoryID: .trash, env: env) }

        #expect(scan().accessState == .accessible, "an empty Trash is not locked")

        try Data(repeating: 1, count: 4096).write(to: trash.appendingPathComponent("a.txt"))
        #expect(scan().accessState == .accessible)
        #expect(scan().items.count == 1)

        if getuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: trash.path)
            let denied = scan()
            #expect(denied.accessState == .requiresFullDiskAccess(reason: "Full Disk Access required to inspect the Trash."))
            #expect(denied.items.isEmpty)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: trash.path)
        }

        try FileManager.default.removeItem(at: trash)
        #expect(scan().accessState == .accessible, "a missing Trash is not locked")
    }

    @Test func emptyingSelectedItemsDeletesOnlyThoseAndDryRunKeepsAll() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trash = home.appendingPathComponent(".Trash")
        try Data(repeating: 1, count: 4096).write(to: trash.appendingPathComponent("a.txt"))
        try Data(repeating: 1, count: 4096).write(to: trash.appendingPathComponent("b.txt"))
        let env = environment(home: home)
        let logs = home.appendingPathComponent("logs")

        let items = try #require(TrashBinScanner.scan(environment: env).first).items
        let a = try #require(items.first { $0.displayName == "a.txt" })

        let dry = try await Cleaner().clean(items: [a], environment: env, dryRun: true, logsDirectory: logs)
        #expect(dry.isDryRun && dry.emptiedTrashCount == 1)
        #expect(FileManager.default.fileExists(atPath: a.path))

        let live = try await Cleaner().clean(items: [a], environment: env, dryRun: false, logsDirectory: logs)
        #expect(live.emptiedTrashCount == 1 && live.skippedItems.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("b.txt").path))
    }

    @Test func volumeNameFallsBackToFolderName() {
        #expect(TrashBinScanner.volumeName(forTrash: "/Volumes/NoSuchDrive-\(UUID().uuidString.prefix(4))/.Trashes/501").hasPrefix("NoSuchDrive-"))
    }
}
