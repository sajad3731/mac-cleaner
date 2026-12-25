import Foundation

public enum CleanupCategoryID: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case userCaches
    case userLogs
    case temporaryCaches
    case xcodeJunk
    case xcodeArchives
    case developerCaches
    case mailDownloads
    case oldInstallers
    case trash
    case systemCaches
    case systemLogs

    public var id: String { rawValue }

    public var isSystemLevel: Bool {
        switch self {
        case .systemCaches, .systemLogs:
            return true
        default:
            return false
        }
    }

    public var defaultChecked: Bool {
        switch self {
        case .userCaches, .userLogs, .xcodeJunk, .developerCaches, .mailDownloads, .trash, .systemCaches, .systemLogs:
            return true
        case .temporaryCaches, .xcodeArchives, .oldInstallers:
            return false
        }
    }

    public var symbolName: String {
        switch self {
        case .userCaches: return "internaldrive"
        case .userLogs: return "doc.text"
        case .temporaryCaches: return "clock.arrow.trianglehead.counterclockwise.rotate.90"
        case .xcodeJunk: return "hammer"
        case .xcodeArchives: return "archivebox"
        case .developerCaches: return "wrench.and.screwdriver"
        case .mailDownloads: return "envelope.open"
        case .oldInstallers: return "shippingbox"
        case .trash: return "trash"
        case .systemCaches: return "gearshape.2"
        case .systemLogs: return "list.bullet.rectangle"
        }
    }

    public var title: String {
        switch self {
        case .userCaches: return "User Caches"
        case .userLogs: return "User Logs"
        case .temporaryCaches: return "Temporary Caches"
        case .xcodeJunk: return "Xcode Junk"
        case .xcodeArchives: return "Xcode Archives"
        case .developerCaches: return "Developer Caches"
        case .mailDownloads: return "Mail Downloads"
        case .oldInstallers: return "Old Installers"
        case .trash: return "Trash"
        case .systemCaches: return "System Caches"
        case .systemLogs: return "System Logs"
        }
    }

    public var explanation: String {
        switch self {
        case .userCaches:
            return "Application caches in ~/Library/Caches that regenerate when needed."
        case .userLogs:
            return "User application logs older than the threshold and DiagnosticReports."
        case .temporaryCaches:
            return "System-managed per-user cache files untouched for 3 or more days."
        case .xcodeJunk:
            return "DerivedData, older iOS DeviceSupport, CoreSimulator caches, and unavailable simulators."
        case .xcodeArchives:
            return "Archived app builds in ~/Library/Developer/Xcode/Archives."
        case .developerCaches:
            return "Package manager and build caches (npm, pnpm, Yarn, Bun, Gradle, CocoaPods, pip, Homebrew, Go)."
        case .mailDownloads:
            return "Cached attachments downloaded by Apple Mail."
        case .oldInstallers:
            return "Disk images, installer packages, and app installer archives in ~/Downloads older than the threshold."
        case .trash:
            return "Items currently in your Trash and mounted volume Trashes."
        case .systemCaches:
            return "Shared system-wide caches in /Library/Caches."
        case .systemLogs:
            return "Old system logs, DiagnosticReports, rotated archives, and ASL logs."
        }
    }
}

public enum CleanupDeletionAction: String, Codable, Sendable, Equatable {
    case permanentDelete
    case permanentDeleteContents
    case emptyTrash
    case simctlDeleteUnavailable
}

public enum CleanupAccessState: Sendable, Equatable {
    case accessible
    case requiresFullDiskAccess(reason: String)
    case requiresPrivilegedHelper(reason: String)
    case helperNeedsApproval(reason: String)
    case unavailableNoSigningIdentity(reason: String)

    public var isLocked: Bool {
        if case .accessible = self { return false }
        return true
    }

    public var lockReason: String? {
        switch self {
        case .accessible:
            return nil
        case .requiresFullDiskAccess(let reason),
             .requiresPrivilegedHelper(let reason),
             .helperNeedsApproval(let reason),
             .unavailableNoSigningIdentity(let reason):
            return reason
        }
    }
}

public struct CleanupItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let categoryID: CleanupCategoryID
    public let displayName: String
    public let path: String
    public let sizeBytes: Int64
    public let modifiedDate: Date?
    public let action: CleanupDeletionAction
    public let bundleIdentifier: String?
    public var isSelected: Bool

    public init(
        id: String? = nil,
        categoryID: CleanupCategoryID,
        displayName: String,
        path: String,
        sizeBytes: Int64,
        modifiedDate: Date?,
        action: CleanupDeletionAction,
        bundleIdentifier: String? = nil,
        isSelected: Bool
    ) {
        self.id = id ?? "\(categoryID.rawValue):\(path)"
        self.categoryID = categoryID
        self.displayName = displayName
        self.path = path
        self.sizeBytes = max(0, sizeBytes)
        self.modifiedDate = modifiedDate
        self.action = action
        self.bundleIdentifier = bundleIdentifier
        self.isSelected = isSelected
    }
}

public struct CleanupCategoryResult: Identifiable, Sendable, Equatable {
    public let id: CleanupCategoryID
    public let title: String
    public let explanation: String
    public let symbolName: String
    public let defaultChecked: Bool
    public let isSystemLevel: Bool
    public let accessState: CleanupAccessState
    public var items: [CleanupItem]

    public init(
        id: CleanupCategoryID,
        accessState: CleanupAccessState = .accessible,
        items: [CleanupItem]
    ) {
        self.id = id
        self.title = id.title
        self.explanation = id.explanation
        self.symbolName = id.symbolName
        self.defaultChecked = id.defaultChecked
        self.isSystemLevel = id.isSystemLevel
        self.accessState = accessState
        self.items = items
    }

    public var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.sizeBytes }
    }

    public var selectedBytes: Int64 {
        items.filter(\.isSelected).reduce(0) { $0 + $1.sizeBytes }
    }

    public var selectedCount: Int {
        items.count(where: \.isSelected)
    }

    public var isAllSelected: Bool {
        !items.isEmpty && items.allSatisfy(\.isSelected)
    }

    public var isPartiallySelected: Bool {
        let count = selectedCount
        return count > 0 && count < items.count
    }
}

public struct CleanupSkippedItem: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let path: String
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

public struct CleanupReport: Sendable, Equatable {
    public let freedBytes: Int64
    public let cleanedCount: Int
    public let emptiedTrashCount: Int
    public let skippedItems: [CleanupSkippedItem]
    public let logFileURL: URL
    public let isDryRun: Bool

    public init(
        freedBytes: Int64,
        cleanedCount: Int,
        emptiedTrashCount: Int,
        skippedItems: [CleanupSkippedItem],
        logFileURL: URL,
        isDryRun: Bool
    ) {
        self.freedBytes = freedBytes
        self.cleanedCount = cleanedCount
        self.emptiedTrashCount = emptiedTrashCount
        self.skippedItems = skippedItems
        self.logFileURL = logFileURL
        self.isDryRun = isDryRun
    }
}

public struct ScanCategoryProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case scanning
        case finished(bytes: Int64, locked: Bool)
    }

    public let categoryID: CleanupCategoryID
    public let phase: Phase

    public init(categoryID: CleanupCategoryID, phase: Phase) {
        self.categoryID = categoryID
        self.phase = phase
    }
}
