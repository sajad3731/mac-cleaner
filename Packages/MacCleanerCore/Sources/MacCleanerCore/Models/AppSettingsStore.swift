import Foundation
import MacCleanerShared
import Observation

public struct ExclusionEntry: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case path
        case bundleID
    }

    public let id: UUID
    public let kind: Kind
    public let value: String

    public init(id: UUID = UUID(), kind: Kind, value: String) {
        self.id = id
        self.kind = kind
        self.value = value
    }

    /// Whether this entry keeps the item at `path` from being cleaned. A path entry covers the
    /// excluded path, everything inside it, and any folder that contains it: cleaning such a
    /// folder as a whole would delete the excluded path too.
    public func excludes(path: String, bundleID: String?) -> Bool {
        switch kind {
        case .path:
            let item = Self.comparablePath(path)
            let excluded = Self.comparablePath(value)
            return item == excluded || item.hasPrefix(excluded + "/") || excluded.hasPrefix(item + "/")
        case .bundleID:
            let target = value.lowercased()
            if bundleID?.lowercased() == target { return true }
            let filename = (PathPolicy.cleanLexicalPath(path) as NSString).lastPathComponent.lowercased()
            return filename == target || filename.hasPrefix(target + ".")
        }
    }

    /// Lowercased (APFS ignores case by default), and without the `/private` prefix that
    /// `standardizingPath` drops from paths such as `/private/var/log`.
    private static func comparablePath(_ path: String) -> String {
        let clean = PathPolicy.cleanLexicalPath(path).lowercased()
        for alias in ["/var", "/tmp", "/etc"] where clean == "/private" + alias || clean.hasPrefix("/private\(alias)/") {
            return String(clean.dropFirst("/private".count))
        }
        return clean
    }
}

public struct AppSettingsSnapshot: Sendable, Equatable {
    public let showDockIcon: Bool
    public let skipRunningAppCaches: Bool
    public let logAgeThresholdDays: Int
    public let oldInstallerAgeThresholdDays: Int
    public let exclusions: [ExclusionEntry]

    public init(
        showDockIcon: Bool,
        skipRunningAppCaches: Bool,
        logAgeThresholdDays: Int,
        oldInstallerAgeThresholdDays: Int,
        exclusions: [ExclusionEntry]
    ) {
        self.showDockIcon = showDockIcon
        self.skipRunningAppCaches = skipRunningAppCaches
        self.logAgeThresholdDays = logAgeThresholdDays
        self.oldInstallerAgeThresholdDays = oldInstallerAgeThresholdDays
        self.exclusions = exclusions
    }
}

@MainActor
@Observable
public final class AppSettingsStore {
    private enum Keys {
        static let showDockIcon = "settings.showDockIcon"
        static let skipRunningAppCaches = "settings.skipRunningAppCaches"
        static let logAgeThresholdDays = "settings.logAgeThresholdDays"
        static let oldInstallerAgeThresholdDays = "settings.oldInstallerAgeThresholdDays"
        static let exclusions = "settings.exclusions"
        static let didShowFDAOnboarding = "onboarding.didShowFDA"
        static let checkAppUpdatesOnline = "settings.checkAppUpdatesOnline"
        static let lastScanDate = "stats.lastScanDate"
        static let lastScanJunkBytes = "stats.lastScanJunkBytes"
    }

    private let defaults: UserDefaults

    public var showDockIcon: Bool {
        didSet { defaults.set(showDockIcon, forKey: Keys.showDockIcon) }
    }

    public var skipRunningAppCaches: Bool {
        didSet { defaults.set(skipRunningAppCaches, forKey: Keys.skipRunningAppCaches) }
    }

    public var logAgeThresholdDays: Int {
        didSet {
            let clamped = max(1, min(365, logAgeThresholdDays))
            if clamped != logAgeThresholdDays {
                logAgeThresholdDays = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.logAgeThresholdDays)
        }
    }

    public var oldInstallerAgeThresholdDays: Int {
        didSet {
            let clamped = max(1, min(365, oldInstallerAgeThresholdDays))
            if clamped != oldInstallerAgeThresholdDays {
                oldInstallerAgeThresholdDays = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.oldInstallerAgeThresholdDays)
        }
    }

    public var exclusions: [ExclusionEntry] {
        didSet { persistExclusions() }
    }

    /// Off by default: App Updater contacts each app's update feed, the App Store lookup API,
    /// and Homebrew only after the user turns this on.
    public var checkAppUpdatesOnline: Bool {
        didSet { defaults.set(checkAppUpdatesOnline, forKey: Keys.checkAppUpdatesOnline) }
    }

    public var didShowFDAOnboarding: Bool {
        didSet { defaults.set(didShowFDAOnboarding, forKey: Keys.didShowFDAOnboarding) }
    }

    public init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults

        self.showDockIcon = userDefaults.object(forKey: Keys.showDockIcon) as? Bool ?? true
        self.skipRunningAppCaches = userDefaults.object(forKey: Keys.skipRunningAppCaches) as? Bool ?? true

        let storedLogDays = userDefaults.object(forKey: Keys.logAgeThresholdDays) as? Int ?? 7
        self.logAgeThresholdDays = max(1, min(365, storedLogDays))

        let storedInstallerDays = userDefaults.object(forKey: Keys.oldInstallerAgeThresholdDays) as? Int ?? 30
        self.oldInstallerAgeThresholdDays = max(1, min(365, storedInstallerDays))

        self.didShowFDAOnboarding = userDefaults.bool(forKey: Keys.didShowFDAOnboarding)
        self.checkAppUpdatesOnline = userDefaults.bool(forKey: Keys.checkAppUpdatesOnline)

        if let data = userDefaults.data(forKey: Keys.exclusions),
           let decoded = try? JSONDecoder().decode([ExclusionEntry].self, from: data) {
            self.exclusions = decoded
        } else {
            self.exclusions = []
        }
    }

    public func addExclusion(kind: ExclusionEntry.Kind, rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = kind == .path ? (trimmed as NSString).standardizingPath : trimmed
        guard !exclusions.contains(where: { $0.kind == kind && $0.value == normalized }) else { return }
        exclusions.append(ExclusionEntry(kind: kind, value: normalized))
    }

    public func removeExclusions(ids: Set<UUID>) {
        exclusions.removeAll { ids.contains($0.id) }
    }

    public func saveLastScanStats(date: Date, bytes: Int64) {
        defaults.set(date.timeIntervalSince1970, forKey: Keys.lastScanDate)
        defaults.set(bytes, forKey: Keys.lastScanJunkBytes)
    }

    public func loadLastScanStats() -> (date: Date, bytes: Int64)? {
        guard let timestamp = defaults.object(forKey: Keys.lastScanDate) as? Double,
              let bytes = defaults.object(forKey: Keys.lastScanJunkBytes) as? Int64 else {
            return nil
        }
        return (Date(timeIntervalSince1970: timestamp), bytes)
    }

    public var snapshot: AppSettingsSnapshot {
        AppSettingsSnapshot(
            showDockIcon: showDockIcon,
            skipRunningAppCaches: skipRunningAppCaches,
            logAgeThresholdDays: logAgeThresholdDays,
            oldInstallerAgeThresholdDays: oldInstallerAgeThresholdDays,
            exclusions: exclusions
        )
    }

    private func persistExclusions() {
        if let data = try? JSONEncoder().encode(exclusions) {
            defaults.set(data, forKey: Keys.exclusions)
        }
    }
}
