import Foundation

public enum AppSortOrder: String, CaseIterable, Identifiable, Sendable {
    case name
    case size
    case lastUsed

    public var id: String { rawValue }
}

public struct InstalledApp: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let bundleFilename: String
    public let bundleIdentifier: String?
    public let version: String
    public let bundleURL: URL
    public let bundleSizeBytes: Int64
    public let lastUsedDate: Date?
    public let isAppStoreApp: Bool
    public let teamIdentifier: String?
    public let entitlementTeamIdentifier: String?
    public let applicationGroups: [String]
    /// True when the bundle cannot be moved by the current user (for example a root-owned
    /// `/Applications` bundle) and needs one administrator authorization.
    public let requiresAdminToRemove: Bool
    /// The app itself is already gone; only its leftovers remain. `bundleURL` is where it
    /// probably lived and is never touched.
    public let isRemoved: Bool

    public init(
        name: String,
        bundleFilename: String,
        bundleIdentifier: String?,
        version: String,
        bundleURL: URL,
        bundleSizeBytes: Int64,
        lastUsedDate: Date?,
        isAppStoreApp: Bool,
        teamIdentifier: String?,
        entitlementTeamIdentifier: String? = nil,
        applicationGroups: [String] = [],
        requiresAdminToRemove: Bool = false,
        isRemoved: Bool = false
    ) {
        // A removed app's guessed location may be taken by a different, installed app.
        self.id = isRemoved ? "removed:\(bundleIdentifier ?? bundleURL.path)" : bundleURL.path
        self.name = name
        self.bundleFilename = bundleFilename
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.bundleURL = bundleURL
        self.bundleSizeBytes = max(0, bundleSizeBytes)
        self.lastUsedDate = lastUsedDate
        self.isAppStoreApp = isAppStoreApp
        self.teamIdentifier = teamIdentifier
        self.entitlementTeamIdentifier = entitlementTeamIdentifier
        self.applicationGroups = applicationGroups
        self.requiresAdminToRemove = requiresAdminToRemove
        self.isRemoved = isRemoved
    }
}

public enum LeftoverConfidence: String, Codable, Sendable, Comparable {
    case high
    case low

    public static func < (lhs: LeftoverConfidence, rhs: LeftoverConfidence) -> Bool {
        lhs == .low && rhs == .high
    }
}

public enum LeftoverCategory: String, CaseIterable, Identifiable, Sendable {
    case applicationSupport
    case cachesAndWebData
    case preferencesAndState
    case containers
    case logs
    case launchItems
    case relatedVendorItems
    case packageReceipts

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .applicationSupport: return "Application Support"
        case .cachesAndWebData: return "Caches & Web Data"
        case .preferencesAndState: return "Preferences & Saved State"
        case .containers: return "Containers"
        case .logs: return "Logs"
        case .launchItems: return "Launch Agents, Daemons & Helpers"
        case .relatedVendorItems: return "Related Files from the Same Developer"
        case .packageReceipts: return "Package Receipts"
        }
    }
}

public enum LeftoverKind: String, Sendable {
    case userApplicationSupport
    case userCaches
    case userHTTPStorages
    case userWebKit
    case userCookies
    case userPreferences
    case userByHostPreferences
    case userSavedState
    case userContainer
    case userApplicationScripts
    case userGroupContainer
    case userLogs
    case userLaunchAgent
    case systemLaunchAgent
    case systemLaunchDaemon
    case systemPrivilegedHelper
    case systemApplicationSupport
    /// An `.app` or `.bundle` installed next to the app by the same developer
    /// (for example a background agent or a companion utility).
    case companionBundle
    /// Vendor data stored under a different name (`Logi`, `Logitech.localized`, `/Users/Shared/<vendor>`).
    case vendorData
    case packageReceipt
}

public struct LeftoverItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let appID: String
    public let category: LeftoverCategory
    public let kind: LeftoverKind
    public let confidence: LeftoverConfidence
    public let requiresHelper: Bool
    public let displayName: String
    public let path: String
    public let packageID: String?
    public let sizeBytes: Int64
    public var isSelected: Bool

    public init(
        appID: String,
        category: LeftoverCategory,
        kind: LeftoverKind,
        confidence: LeftoverConfidence,
        requiresHelper: Bool,
        displayName: String,
        path: String,
        packageID: String? = nil,
        sizeBytes: Int64,
        isSelected: Bool? = nil
    ) {
        self.id = "\(appID):\(kind.rawValue):\(packageID ?? path)"
        self.appID = appID
        self.category = category
        self.kind = kind
        self.confidence = confidence
        self.requiresHelper = requiresHelper
        self.displayName = displayName
        self.path = path
        self.packageID = packageID
        self.sizeBytes = max(0, sizeBytes)
        self.isSelected = isSelected ?? (confidence == .high)
    }
}

public struct UninstallOutcomeItem: Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable {
        case appBundle
        case leftover
        case launchAgent
        case launchDaemon
        case packageReceipt
        case process
    }

    public enum Status: Sendable, Equatable {
        case trashed
        case bootedOut
        case terminated
        case forgotten
        case dryRun
        case failed(reason: String)
    }

    public let id = UUID()
    public let displayName: String
    public let path: String
    public let destinationPath: String?
    public let kind: Kind
    public let status: Status
    public let bytesAffected: Int64

    public init(
        displayName: String,
        path: String,
        destinationPath: String? = nil,
        kind: Kind,
        status: Status,
        bytesAffected: Int64 = 0
    ) {
        self.displayName = displayName
        self.path = path
        self.destinationPath = destinationPath
        self.kind = kind
        self.status = status
        self.bytesAffected = bytesAffected
    }
}

public struct UninstallReport: Sendable, Equatable {
    public let uninstalledApps: [InstalledApp]
    public let succeededItems: [UninstallOutcomeItem]
    public let failedItems: [UninstallOutcomeItem]
    public let totalBytesMoved: Int64
    public let logFileURL: URL
    public let isDryRun: Bool

    public init(
        uninstalledApps: [InstalledApp],
        succeededItems: [UninstallOutcomeItem],
        failedItems: [UninstallOutcomeItem],
        totalBytesMoved: Int64,
        logFileURL: URL,
        isDryRun: Bool
    ) {
        self.uninstalledApps = uninstalledApps
        self.succeededItems = succeededItems
        self.failedItems = failedItems
        self.totalBytesMoved = totalBytesMoved
        self.logFileURL = logFileURL
        self.isDryRun = isDryRun
    }

    /// Files and folders moved to the Trash (or that would be, in a dry run).
    public var movedItemCount: Int {
        succeededItems.count { item in
            (item.kind == .appBundle || item.kind == .leftover)
                && (item.status == .trashed || item.status == .dryRun)
        }
    }

    /// Launch jobs booted out and background processes stopped.
    public var stoppedCount: Int {
        succeededItems.count { item in
            item.status == .bootedOut || item.status == .terminated
                || (item.status == .dryRun && (item.kind == .launchAgent || item.kind == .launchDaemon || item.kind == .process))
        }
    }

    public var forgottenReceiptCount: Int {
        succeededItems.count { $0.kind == .packageReceipt }
    }

    /// App bundles that were selected but are still on disk after the run.
    public var appsStillInstalled: [UninstallOutcomeItem] {
        failedItems.filter { $0.kind == .appBundle }
    }

    public var isPartialSuccess: Bool {
        !failedItems.isEmpty && !succeededItems.isEmpty
    }
}
