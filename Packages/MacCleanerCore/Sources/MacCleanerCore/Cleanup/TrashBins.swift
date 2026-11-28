import Foundation
import MacCleanerShared

/// One Trash folder: the user's own, or the per-user Trash on a mounted volume.
public struct TrashBin: Sendable, Identifiable, Equatable {
    public enum Kind: Sendable, Equatable {
        case home
        case volume
    }

    public var id: String { path }
    public let kind: Kind
    /// "Trash" for the home Trash, otherwise the volume's name.
    public let name: String
    public let path: String
    /// Top-level items, largest first.
    public let items: [CleanupItem]
    /// False when the folder could not be listed (the home Trash needs Full Disk Access).
    public let isReadable: Bool

    public init(kind: Kind, name: String, path: String, items: [CleanupItem], isReadable: Bool) {
        self.kind = kind
        self.name = name
        self.path = path
        self.items = items
        self.isReadable = isReadable
    }

    public var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.sizeBytes }
    }
}

public enum TrashBinScanner {
    /// Lists every Trash folder with its items. Read-only. Volume bins that are empty are still listed.
    public static func scan(environment env: CleanupEnvironment) -> [TrashBin] {
        let policy = PathPolicy(homeDirectory: env.homeDirectory)
        let allowedRoots = policy.userAllowedCleanupRoots
        let homeTrash = PathPolicy.cleanLexicalPath("\(env.homeDirectory)/.Trash")

        return CleanupRuleEvaluator.trashDirectories(env: env).map { directory in
            let listed = CleanupRuleEvaluator.trashItems(in: directory, env: env, policy: policy, allowedRoots: allowedRoots)
            let isHome = PathPolicy.cleanLexicalPath(directory) == homeTrash
            return TrashBin(
                kind: isHome ? .home : .volume,
                name: isHome ? "Trash" : volumeName(forTrash: directory),
                path: directory,
                items: listed ?? [],
                isReadable: listed != nil
            )
        }
    }

    /// `/Volumes/Backup/.Trashes/501` → the volume's localized name, or `Backup`.
    static func volumeName(forTrash path: String) -> String {
        let volume = ((path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let url = URL(filePath: volume, directoryHint: .isDirectory)
        if let name = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName, !name.isEmpty {
            return name
        }
        return (volume as NSString).lastPathComponent
    }
}
