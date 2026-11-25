import Foundation
import MacCleanerShared
import Testing

@Suite("PathPolicy Security Tests")
struct PathPolicyTests {
    private func makeTempHome() throws -> URL {
        let dir = URL(filePath: "/tmp")
            .appendingPathComponent("MacCleanerPolicyTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Rejects empty, relative, null-byte, and dot traversal paths")
    func rejectsMalformedAndTraversalPaths() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let policy = PathPolicy(homeDirectory: home.path)
        let roots = policy.userAllowedCleanupRoots

        #expect(throws: PathValidationError.emptyPath) {
            try policy.validate(path: "", context: .cleanupOrLeftover(allowedRoots: roots))
        }
        #expect(throws: PathValidationError.relativePath) {
            try policy.validate(path: "Library/Caches/foo", context: .cleanupOrLeftover(allowedRoots: roots))
        }
        #expect(throws: PathValidationError.containsNullByte) {
            try policy.validate(path: "\(home.path)/Library/Caches/foo\0bar", context: .cleanupOrLeftover(allowedRoots: roots))
        }
        #expect(throws: PathValidationError.containsTraversalComponent) {
            try policy.validate(path: "\(home.path)/Library/Caches/../Keychains/login.keychain", context: .cleanupOrLeftover(allowedRoots: roots))
        }
        #expect(throws: PathValidationError.containsTraversalComponent) {
            try policy.validate(path: "\(home.path)/Library/Caches/./foo", context: .cleanupOrLeftover(allowedRoots: roots))
        }
    }

    @Test("Enforces hardcoded deny list across system and user protected directories")
    func enforcesHardcodedDenyList() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let policy = PathPolicy(homeDirectory: home.path)
        let broadRoots = ["/", home.path]

        let deniedPaths = [
            "/System/Library/Caches/foo",
            "/usr/local/cache",
            "/bin/sh",
            "/sbin/launchd",
            "/private/var/db/receipts/foo",
            "/private/var/vm/sleepimage",
            "/private/var/folders/ab/cdefgh/T/TemporaryItems",
            "\(home.path)/Library/Keychains/login.keychain-db",
            "\(home.path)/Library/Mobile Documents/com~apple~CloudDocs/doc.txt",
            "\(home.path)/Library/CloudStorage/iCloud/file",
            "\(home.path)/Library/Mail/V10/Envelope Index",
            "\(home.path)/Library/Messages/chat.db",
            "\(home.path)/Library/Photos/database",
            "\(home.path)/Pictures/Photos Library.photoslibrary/database",
            "/Volumes/Backup/Backups.backupdb/Mac",
            "/Volumes/.timemachine/snapshot"
        ]

        for path in deniedPaths {
            #expect(throws: PathValidationError.self) {
                try policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: broadRoots))
            }
        }
    }

    @Test("Protects application bundle internals while permitting whole app uninstall and trashed apps")
    func protectsAppBundleInternals() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let policy = PathPolicy(homeDirectory: home.path)

        // Modifying internals is always denied.
        #expect(throws: PathValidationError.insideApplicationBundle) {
            try policy.validate(
                path: "/Applications/Sample.app/Contents/Resources/en.lproj",
                context: .applicationBundle(allowedRoots: ["/Applications"])
            )
        }

        // Real .app bundle inside caches is protected, while a cache folder merely named com.vendor.App is allowed.
        let realAppInCaches = home.appendingPathComponent("Library/Caches/Weird.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: realAppInCaches, withIntermediateDirectories: true)
        #expect(throws: PathValidationError.insideApplicationBundle) {
            try policy.validate(
                path: "\(home.path)/Library/Caches/Weird.app",
                context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
            )
        }
        let reverseDNSCache = try policy.validate(
            path: "\(home.path)/Library/Caches/com.vendor.App",
            context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
        )
        #expect(reverseDNSCache == "\(home.path)/Library/Caches/com.vendor.App")

        // Whole .app in /Applications is valid for uninstaller.
        let appBundle = try policy.validate(
            path: "/Applications/Sample.app",
            context: .applicationBundle(allowedRoots: ["/Applications"])
        )
        #expect(appBundle == "/Applications/Sample.app")

        // Whole .app already in ~/.Trash is valid for Trash cleanup.
        let trashedApp = try policy.validate(
            path: "\(home.path)/.Trash/Sample.app",
            context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
        )
        #expect(trashedApp == "\(home.path)/.Trash/Sample.app")
    }

    @Test("Prevents prefix spoofing and symlink escape attacks")
    func preventsPrefixSpoofingAndSymlinkEscapes() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let cachesDir = home.appendingPathComponent("Library/Caches", isDirectory: true)
        let outsideDir = home.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outsideSecret)

        let policy = PathPolicy(homeDirectory: home.path)

        // Prefix spoof: ~/Library/CachesEvil is NOT inside ~/Library/Caches
        #expect(throws: PathValidationError.outsideAllowedRoots) {
            try policy.validate(
                path: "\(home.path)/Library/CachesEvil/item",
                context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
            )
        }

        // Exact root cannot be passed to cleanupOrLeftover (only directoryContents)
        #expect(throws: PathValidationError.outsideAllowedRoots) {
            try policy.validate(
                path: cachesDir.path,
                context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
            )
        }
        let exactForContents = try policy.validate(
            path: cachesDir.path,
            context: .directoryContents(allowedRoots: policy.userAllowedCleanupRoots)
        )
        #expect(exactForContents == cachesDir.path)

        // Live symlink pointing outside root
        let escapingSymlink = cachesDir.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: escapingSymlink, withDestinationURL: outsideDir)
        #expect(throws: PathValidationError.symlinkEscapesRoot) {
            try policy.validate(
                path: escapingSymlink.path,
                context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
            )
        }
        #expect(throws: PathValidationError.symlinkEscapesRoot) {
            try policy.validate(
                path: escapingSymlink.appendingPathComponent("secret.txt").path,
                context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
            )
        }

        // Dangling symlink pointing outside root
        let danglingSymlink = cachesDir.appendingPathComponent("dangling-escape")
        try FileManager.default.createSymbolicLink(
            atPath: danglingSymlink.path,
            withDestinationPath: "/etc/nonexistent-target"
        )
        #expect(throws: PathValidationError.symlinkEscapesRoot) {
            try policy.validate(
                path: danglingSymlink.path,
                context: .cleanupOrLeftover(allowedRoots: policy.userAllowedCleanupRoots)
            )
        }
    }
}
