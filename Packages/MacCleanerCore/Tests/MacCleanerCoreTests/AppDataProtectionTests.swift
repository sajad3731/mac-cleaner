import Darwin
import Foundation
import MacCleanerCore
import MacCleanerShared
import Synchronization
import Testing

/// Moves items by deleting them, except that app data containers are refused the way
/// macOS refuses them without Full Disk Access, until `grantFullDiskAccess()`.
private final class ContainerProtectingRuntime: UninstallerRuntimeProviding, @unchecked Sendable {
    private let state = Mutex<(fullDiskAccess: Bool, recycled: [String])>((false, []))
    var recycled: [String] { state.withLock { $0.recycled } }
    func grantFullDiskAccess() { state.withLock { $0.fullDiskAccess = true } }

    func runningInstances(bundleIdentifier: String) -> [pid_t] { [] }
    func terminateApplication(pid: pid_t, force: Bool) -> Bool { true }
    func bootoutUserAgent(uid: UInt32, plistPath: String) throws {}
    func recycleToTrash(url: URL) async throws -> URL? {
        let allowed = state.withLock { $0.fullDiskAccess }
        if !allowed, url.path.contains("/Library/Containers/") {
            // Same shape NSWorkspace.recycle reports: Cocoa 513 wrapping POSIX EPERM.
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: [
                NSLocalizedDescriptionKey: "You do not have permission to move the file “App” to the trash.",
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
            ])
        }
        try FileManager.default.removeItem(at: url)
        state.withLock { $0.recycled.append(url.path) }
        return nil
    }
}

private struct UnusedExecutor: PrivilegedExecuting {
    func execute(_ operations: [PrivilegedOperation], validator: PrivilegedOperationValidator, prompt: String) async throws -> [PrivilegedOperationResult] {
        Issue.record("No privileged step expected for user-owned items.")
        return operations.map { _ in PrivilegedOperationResult(status: .failed("unexpected")) }
    }
}

@Suite("App data container protection")
struct AppDataProtectionTests {
    @Test("Recognizes app data containers and permission errors")
    func classification() {
        #expect(AppDataProtection.isProtectedContainer("/Users/me/Library/Containers/com.example.App"))
        #expect(AppDataProtection.isProtectedContainer("/Users/me/Library/Containers/com.example.App/Data/Library"))
        #expect(!AppDataProtection.isProtectedContainer("/Users/me/Library/Containers"))
        #expect(!AppDataProtection.isProtectedContainer("/Users/me/Library/Group Containers/TEAM.com.example"))
        #expect(!AppDataProtection.isProtectedContainer("/Users/me/Library/Caches/com.example.App"))

        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 4, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        ])
        #expect(AppDataProtection.isPermissionError(wrapped))
        #expect(AppDataProtection.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
        #expect(!AppDataProtection.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)))

        let permission = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: [NSLocalizedDescriptionKey: "denied"])
        #expect(AppDataProtection.failureReason(for: "/Users/me/Library/Containers/x", error: permission) == AppDataProtection.fullDiskAccessReason)
        #expect(AppDataProtection.failureReason(for: "/Users/me/Library/Caches/x", error: permission) == "denied")
    }

    @Test("A refused container gets a Full Disk Access reason; a retry after granting removes it")
    func refusedContainerThenRetry() async throws {
        let base = URL(filePath: "/private/tmp").appendingPathComponent("MacCleanerFDA-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        let apps = base.appendingPathComponent("Applications")
        let logs = base.appendingPathComponent("Logs")
        let bundle = apps.appendingPathComponent("Example.app")
        let container = home.appendingPathComponent("Library/Containers/com.example.App")
        let prefs = home.appendingPathComponent("Library/Preferences/com.example.App.plist")
        for file in [bundle.appendingPathComponent("Contents/Info.plist"), container.appendingPathComponent("Data/state.db"), prefs] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: 2048).write(to: file)
        }

        let app = InstalledApp(
            name: "Example", bundleFilename: "Example", bundleIdentifier: "com.example.App", version: "1",
            bundleURL: bundle, bundleSizeBytes: 2048, lastUsedDate: nil, isAppStoreApp: false, teamIdentifier: nil
        )
        func leftover(_ url: URL, _ kind: LeftoverKind, _ category: LeftoverCategory) -> LeftoverItem {
            LeftoverItem(appID: app.id, category: category, kind: kind, confidence: .high, requiresHelper: false,
                         displayName: url.lastPathComponent, path: url.path, sizeBytes: 2048)
        }
        let containerItem = leftover(container, .userContainer, .containers)
        let prefsItem = leftover(prefs, .userPreferences, .preferencesAndState)
        #expect(containerItem.needsFullDiskAccess)
        #expect(!prefsItem.needsFullDiskAccess)

        let runtime = ContainerProtectingRuntime()
        let service = UninstallerService()
        func run(_ plan: UninstallSelectionPlan) async throws -> UninstallReport {
            try await service.uninstall(
                plans: [plan],
                homeDirectory: home.path,
                allowedApplicationRoots: [apps.path],
                systemLeftoverRoots: [],
                dryRun: false,
                logsDirectory: logs,
                runtime: runtime,
                privilegedExecutor: UnusedExecutor()
            )
        }

        let first = try await run(UninstallSelectionPlan(app: app, leftovers: [containerItem, prefsItem]))
        #expect(first.failedItems.map(\.path) == [container.path])
        #expect(first.failedForMissingFullDiskAccess.count == 1)
        #expect(!FileManager.default.fileExists(atPath: bundle.path))
        #expect(!FileManager.default.fileExists(atPath: prefs.path))
        #expect(FileManager.default.fileExists(atPath: container.path))

        // Retry the failed item only, as Retry Failed Items does; the bundle is already gone.
        runtime.grantFullDiskAccess()
        var retryContainer = containerItem
        retryContainer.isSelected = true
        var skippedPrefs = prefsItem
        skippedPrefs.isSelected = false
        let second = try await run(UninstallSelectionPlan(app: app, leftovers: [retryContainer, skippedPrefs]))
        #expect(second.failedItems.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: container.path))
        #expect(second.uninstalledApps.map(\.id) == [app.id])
        #expect(runtime.recycled.filter { $0 == bundle.path }.count == 1)
    }
}
