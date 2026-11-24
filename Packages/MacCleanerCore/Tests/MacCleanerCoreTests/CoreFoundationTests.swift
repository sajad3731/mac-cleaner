import Foundation
import MacCleanerCore
import MacCleanerShared
import Testing

@Suite("Core Foundation & PathPolicy Smoke Tests")
struct CoreFoundationTests {
    @Test("App constants match Mac Cleaner identifiers")
    func constantsMatchMacCleaner() {
        #expect(AppConstants.displayName == "Mac Cleaner")
        #expect(AppConstants.bundleIdentifier == "com.sajad.MacCleaner")
        #expect(AppConstants.helperBundleIdentifier == "com.sajad.MacCleaner.Helper")
        #expect(AppConstants.logsDirectoryName == "MacCleaner")
        #expect(AppConstants.helperProtocolVersion == 1)
    }

    @Test("DryRunConfig detects -dryRun YES launch argument")
    func dryRunArgumentDetection() {
        let suiteName = "com.sajad.MacCleaner.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!DryRunConfig.isEnabled(arguments: ["MacCleaner"], userDefaults: defaults))
        #expect(DryRunConfig.isEnabled(arguments: ["MacCleaner", "-dryRun", "YES"], userDefaults: defaults))
        #expect(DryRunConfig.isEnabled(arguments: ["MacCleaner", "--dry-run"], userDefaults: defaults))
    }

    @Test("AppSettingsStore uses expected defaults and normalizes exclusions")
    @MainActor
    func settingsStoreDefaultsAndExclusions() {
        let suiteName = "com.sajad.MacCleaner.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppSettingsStore(userDefaults: defaults)
        #expect(store.showDockIcon == true)
        #expect(store.skipRunningAppCaches == true)
        #expect(store.logAgeThresholdDays == 7)
        #expect(store.oldInstallerAgeThresholdDays == 30)
        #expect(store.exclusions.isEmpty)

        store.addExclusion(kind: .bundleID, rawValue: "  com.example.App  ")
        store.addExclusion(kind: .bundleID, rawValue: "com.example.App")
        #expect(store.exclusions.count == 1)
        #expect(store.exclusions.first?.value == "com.example.App")

        store.removeExclusions(ids: Set(store.exclusions.map(\.id)))
        #expect(store.exclusions.isEmpty)
    }

    @Test("PathPolicy rejects traversal and hardcoded denied paths")
    func pathPolicyBasicSafety() throws {
        let tempHome = URL(filePath: "/tmp")
            .appendingPathComponent("MacCleanerPolicySmoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let policy = PathPolicy(homeDirectory: tempHome.path)
        let allowedCacheRoot = tempHome.appendingPathComponent("Library/Caches").path
        try FileManager.default.createDirectory(atPath: allowedCacheRoot, withIntermediateDirectories: true)

        #expect(throws: PathValidationError.containsTraversalComponent) {
            try policy.validate(
                path: "\(allowedCacheRoot)/../Keychains/login.keychain",
                context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
            )
        }

        #expect(throws: PathValidationError.self) {
            try policy.validate(
                path: "/System/Library/Caches/com.apple.test",
                context: .cleanupOrLeftover(allowedRoots: PathPolicy.systemAllowedCleanupRoots)
            )
        }

        #expect(throws: PathValidationError.deniedPath("/private/var/folders/*/*/T")) {
            try policy.validate(
                path: FileManager.default.temporaryDirectory.appendingPathComponent("session-file").path,
                context: .cleanupOrLeftover(allowedRoots: [FileManager.default.temporaryDirectory.path])
            )
        }

        let validFile = "\(allowedCacheRoot)/com.example.demo/cache.bin"
        let validated = try policy.validate(
            path: validFile,
            context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
        )
        #expect(validated == validFile)
    }
}
