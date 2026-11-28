import Foundation

/// A third-party launchd job: a LaunchAgent (runs in the user's session) or a LaunchDaemon (runs as root).
public struct BackgroundItem: Sendable, Identifiable, Hashable {
    public enum Kind: String, Sendable, CaseIterable {
        /// `~/Library/LaunchAgents`: this user only.
        case userAgent
        /// `/Library/LaunchAgents`: every user's session.
        case systemAgent
        /// `/Library/LaunchDaemons`: the system domain, as root.
        case daemon
    }

    public var id: String { plistPath }
    public let kind: Kind
    public let plistPath: String
    public let label: String
    /// `Program`, or the first `ProgramArguments` entry.
    public let programPath: String?
    /// The app that owns the job, or a vendor name taken from the label.
    public let ownerName: String
    public let ownerAppPath: String?
    public let runsAtLoad: Bool
    public let keepsAlive: Bool
    /// False when launchd's disabled override (or the plist's `Disabled` key) turns the job off.
    public let isEnabled: Bool
    /// True when the job is bootstrapped in its launchd domain right now.
    public let isLoaded: Bool
    /// True when launchd reports a live process for the job (`state = running`). On-demand jobs can be loaded but idle.
    public let isRunning: Bool
    /// True when the program the job starts no longer exists: a leftover of a deleted app.
    public let isProgramMissing: Bool
    /// True when moving the plist to the Trash needs administrator rights (root-owned file).
    public let needsAdminToRemove: Bool

    public init(
        kind: Kind,
        plistPath: String,
        label: String,
        programPath: String?,
        ownerName: String,
        ownerAppPath: String?,
        runsAtLoad: Bool,
        keepsAlive: Bool,
        isEnabled: Bool,
        isLoaded: Bool,
        isRunning: Bool = false,
        isProgramMissing: Bool,
        needsAdminToRemove: Bool
    ) {
        self.kind = kind
        self.plistPath = plistPath
        self.label = label
        self.programPath = programPath
        self.ownerName = ownerName
        self.ownerAppPath = ownerAppPath
        self.runsAtLoad = runsAtLoad
        self.keepsAlive = keepsAlive
        self.isEnabled = isEnabled
        self.isLoaded = isLoaded
        self.isRunning = isRunning
        self.isProgramMissing = isProgramMissing
        self.needsAdminToRemove = needsAdminToRemove
    }

    /// Daemons live in the system domain, so turning them on or off needs administrator rights.
    public var needsAdminToToggle: Bool { kind == .daemon }

    /// The launchd domain the job is managed in.
    public func domain(uid: UInt32) -> String {
        kind == .daemon ? "system" : "gui/\(uid)"
    }

    public func serviceTarget(uid: UInt32) -> String {
        "\(domain(uid: uid))/\(label)"
    }
}

/// An app or file that opens when the user logs in (System Settings → General → Login Items → Open at Login).
public struct LoginItem: Sendable, Identifiable, Hashable {
    public var id: String { path.isEmpty ? "name:\(name)" : path }
    public let name: String
    public let path: String
    public let isHidden: Bool
    /// False when the item points at something that no longer exists.
    public let exists: Bool

    public init(name: String, path: String, isHidden: Bool, exists: Bool) {
        self.name = name
        self.path = path
        self.isHidden = isHidden
        self.exists = exists
    }
}

public struct StartupActionFailure: Sendable, Hashable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let reason: String

    public init(name: String, path: String, reason: String) {
        self.name = name
        self.path = path
        self.reason = reason
    }
}

public struct StartupRemovalReport: Sendable, Equatable {
    public let removedIDs: [String]
    public let failures: [StartupActionFailure]
    public let logFileURL: URL?

    public init(removedIDs: [String], failures: [StartupActionFailure], logFileURL: URL?) {
        self.removedIDs = removedIDs
        self.failures = failures
        self.logFileURL = logFileURL
    }
}

public enum StartupItemError: Error, LocalizedError, Equatable {
    /// macOS refused the Apple Event to System Events (Privacy & Security → Automation).
    case automationDenied
    case launchctlFailed(String)
    case invalidItem(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .automationDenied:
            return "Mac Cleaner is not allowed to control System Events. Allow it in System Settings → Privacy & Security → Automation."
        case .launchctlFailed(let message):
            return message
        case .invalidItem(let message):
            return message
        case .failed(let message):
            return message
        }
    }
}
