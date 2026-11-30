import Darwin
import Foundation
import MacCleanerShared

/// One kind of trace left by a browser or macOS, made of one or more files.
public struct PrivacyItem: Sendable, Identifiable, Hashable {
    public enum Kind: String, Sendable, CaseIterable {
        case browsingHistory
        case cookies
        case formHistory
        case recentItems
        case downloadHistory

        public var title: String {
            switch self {
            case .browsingHistory: return "Browsing history"
            case .cookies: return "Cookies"
            case .formHistory: return "Form history"
            case .recentItems: return "Recent items"
            case .downloadHistory: return "Download history"
            }
        }

        public var explanation: String {
            switch self {
            case .browsingHistory: return "Visited pages, top sites, and address bar suggestions."
            case .cookies: return "Website cookies. Deleting them signs you out of websites."
            case .formHistory: return "Text typed into web forms. Saved passwords are not touched."
            case .recentItems: return "Recent documents, apps, and servers in the Apple menu, Finder, and app File menus."
            case .downloadHistory: return "macOS's record of every file downloaded from the internet."
            }
        }
    }

    public var id: String { "\(sourceID):\(kind.rawValue)" }
    public let sourceID: String
    public let kind: Kind
    /// Files that exist right now.
    public let paths: [String]
    public let sizeBytes: Int64
    /// True when at least one file exists but macOS denies access (needs Full Disk Access).
    public let needsFullDiskAccess: Bool

    public init(sourceID: String, kind: Kind, paths: [String], sizeBytes: Int64, needsFullDiskAccess: Bool) {
        self.sourceID = sourceID
        self.kind = kind
        self.paths = paths
        self.sizeBytes = sizeBytes
        self.needsFullDiskAccess = needsFullDiskAccess
    }
}

/// A browser, or macOS itself, and its privacy items.
public struct PrivacySource: Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    /// The app that must be quit before its files are deleted. Nil for macOS.
    public let bundleIdentifier: String?
    public let items: [PrivacyItem]
    /// True while the app is running; its files are left alone until it quits.
    public let isRunning: Bool

    public init(id: String, name: String, bundleIdentifier: String?, items: [PrivacyItem], isRunning: Bool) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.items = items
        self.isRunning = isRunning
    }
}

public struct PrivacyCleanReport: Sendable, Equatable {
    public let removedItemIDs: [String]
    public let freedBytes: Int64
    public let skipped: [CleanupSkippedItem]
    public let logFileURL: URL?
    public let isDryRun: Bool
}

/// Where each browser keeps the files. Paths are relative to the home folder.
struct PrivacyCatalog {
    struct Browser {
        let id: String
        let name: String
        let bundleIdentifier: String
        enum Layout {
            /// `<root>/Default`, `<root>/Profile N`; Opera keeps one profile in the root itself.
            case chromium(root: String)
            /// `<root>/<profile>` for each folder in `Profiles`.
            case firefox(profilesRoot: String)
            case safari
        }
        let layout: Layout
    }

    static let browsers: [Browser] = [
        Browser(id: "safari", name: "Safari", bundleIdentifier: "com.apple.Safari", layout: .safari),
        Browser(id: "chrome", name: "Google Chrome", bundleIdentifier: "com.google.Chrome", layout: .chromium(root: "Library/Application Support/Google/Chrome")),
        Browser(id: "edge", name: "Microsoft Edge", bundleIdentifier: "com.microsoft.edgemac", layout: .chromium(root: "Library/Application Support/Microsoft Edge")),
        Browser(id: "brave", name: "Brave", bundleIdentifier: "com.brave.Browser", layout: .chromium(root: "Library/Application Support/BraveSoftware/Brave-Browser")),
        Browser(id: "arc", name: "Arc", bundleIdentifier: "company.thebrowser.Browser", layout: .chromium(root: "Library/Application Support/Arc/User Data")),
        Browser(id: "vivaldi", name: "Vivaldi", bundleIdentifier: "com.vivaldi.Vivaldi", layout: .chromium(root: "Library/Application Support/Vivaldi")),
        Browser(id: "opera", name: "Opera", bundleIdentifier: "com.operasoftware.Opera", layout: .chromium(root: "Library/Application Support/com.operasoftware.Opera")),
        Browser(id: "chromium", name: "Chromium", bundleIdentifier: "org.chromium.Chromium", layout: .chromium(root: "Library/Application Support/Chromium")),
        Browser(id: "firefox", name: "Firefox", bundleIdentifier: "org.mozilla.firefox", layout: .firefox(profilesRoot: "Library/Application Support/Firefox/Profiles"))
    ]

    /// Chromium keeps bookmarks, passwords, and settings in other files; only these are removed.
    static let chromiumHistoryFiles = [
        "History", "History-journal", "Visited Links", "Top Sites", "Top Sites-journal", "Shortcuts", "Shortcuts-journal"
    ]
    static let chromiumCookieFiles = ["Cookies", "Cookies-journal", "Network/Cookies", "Network/Cookies-journal"]
    /// Firefox history lives in `places.sqlite` together with bookmarks, so it is never deleted.
    static let firefoxCookieFiles = ["cookies.sqlite", "cookies.sqlite-wal", "cookies.sqlite-shm"]
    static let firefoxFormFiles = ["formhistory.sqlite", "formhistory.sqlite-wal", "formhistory.sqlite-shm"]
    static let safariCookieFiles = ["Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"]

    static let sharedFileListDirectory = "Library/Application Support/com.apple.sharedfilelist"
    static let recentListPrefixes = [
        "com.apple.LSSharedFileList.RecentDocuments.",
        "com.apple.LSSharedFileList.RecentApplications.",
        "com.apple.LSSharedFileList.RecentServers.",
        "com.apple.LSSharedFileList.RecentHosts."
    ]
    static let quarantineEvents = "Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2"

    /// Every folder the privacy cleaner may delete inside.
    static func allowedRoots(home: String) -> [String] {
        var roots: [String] = []
        for browser in browsers {
            switch browser.layout {
            case .chromium(let root): roots.append("\(home)/\(root)")
            case .firefox(let profilesRoot): roots.append("\(home)/\(profilesRoot)")
            case .safari:
                roots.append("\(home)/Library/Safari")
                roots.append("\(home)/Library/Containers/com.apple.Safari/Data/Library/Cookies")
            }
        }
        roots.append("\(home)/\(sharedFileListDirectory)")
        roots.append("\(home)/Library/Preferences")
        return roots.map(PathPolicy.cleanLexicalPath)
    }
}

public enum PrivacyScanner {
    /// Read-only. `runningBundleIDs` marks browsers that must be quit before cleaning.
    public static func scan(homeDirectory: String = NSHomeDirectory(), runningBundleIDs: Set<String>) -> [PrivacySource] {
        let home = PathPolicy.cleanLexicalPath(homeDirectory)
        var sources: [PrivacySource] = []

        for browser in PrivacyCatalog.browsers {
            var history: [String] = []
            var cookies: [String] = []
            var forms: [String] = []
            switch browser.layout {
            case .safari:
                history = PathPolicy.safariHistoryFileNames.map { "\(home)/Library/Safari/\($0)" }
                cookies = PrivacyCatalog.safariCookieFiles.map { "\(home)/\($0)" }
            case .chromium(let root):
                for profile in chromiumProfiles(root: "\(home)/\(root)") {
                    history += PrivacyCatalog.chromiumHistoryFiles.map { "\(profile)/\($0)" }
                    cookies += PrivacyCatalog.chromiumCookieFiles.map { "\(profile)/\($0)" }
                }
            case .firefox(let profilesRoot):
                for profile in subdirectories(of: "\(home)/\(profilesRoot)") {
                    cookies += PrivacyCatalog.firefoxCookieFiles.map { "\(profile)/\($0)" }
                    forms += PrivacyCatalog.firefoxFormFiles.map { "\(profile)/\($0)" }
                }
            }
            let items = [
                makeItem(sourceID: browser.id, kind: .browsingHistory, candidates: history),
                makeItem(sourceID: browser.id, kind: .cookies, candidates: cookies),
                makeItem(sourceID: browser.id, kind: .formHistory, candidates: forms)
            ].compactMap { $0 }
            guard !items.isEmpty else { continue }
            sources.append(PrivacySource(
                id: browser.id,
                name: browser.name,
                bundleIdentifier: browser.bundleIdentifier,
                items: items,
                isRunning: runningBundleIDs.contains(browser.bundleIdentifier)
            ))
        }

        let sharedDir = "\(home)/\(PrivacyCatalog.sharedFileListDirectory)"
        var recents: [String] = (try? FileManager.default.contentsOfDirectory(atPath: sharedDir))?
            .filter { name in PrivacyCatalog.recentListPrefixes.contains { name.hasPrefix($0) } }
            .map { "\(sharedDir)/\($0)" } ?? []
        let perApp = "\(sharedDir)/com.apple.LSSharedFileList.ApplicationRecentDocuments"
        recents += ((try? FileManager.default.contentsOfDirectory(atPath: perApp)) ?? [])
            .filter { $0.contains(".sfl") }
            .map { "\(perApp)/\($0)" }
        let systemItems = [
            makeItem(sourceID: "macos", kind: .recentItems, candidates: recents.sorted()),
            makeItem(sourceID: "macos", kind: .downloadHistory, candidates: ["\(home)/\(PrivacyCatalog.quarantineEvents)"])
        ].compactMap { $0 }
        if !systemItems.isEmpty {
            sources.append(PrivacySource(id: "macos", name: "macOS", bundleIdentifier: nil, items: systemItems, isRunning: false))
        }
        return sources
    }

    static func makeItem(sourceID: String, kind: PrivacyItem.Kind, candidates: [String]) -> PrivacyItem? {
        var present: [String] = []
        var size: Int64 = 0
        var denied = false
        for path in candidates {
            var st = stat()
            if lstat(path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
                present.append(path)
                size += Int64(st.st_blocks) * 512
            } else if errno == EPERM || errno == EACCES {
                denied = true
            }
        }
        // A protected folder (such as ~/Library/Safari without Full Disk Access) hides even the file names.
        if present.isEmpty && !denied { return nil }
        return PrivacyItem(sourceID: sourceID, kind: kind, paths: present, sizeBytes: size, needsFullDiskAccess: denied)
    }

    static func chromiumProfiles(root: String) -> [String] {
        var profiles = subdirectories(of: root).filter { path in
            let name = (path as NSString).lastPathComponent
            return name == "Default" || name.hasPrefix("Profile ") || name == "Guest Profile"
        }
        // Opera keeps its single profile in the root folder.
        if FileManager.default.fileExists(atPath: "\(root)/History") {
            profiles.append(root)
        }
        return profiles.sorted()
    }

    static func subdirectories(of directory: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return names.sorted().compactMap { name in
            let path = "\(directory)/\(name)"
            var st = stat()
            guard !name.hasPrefix("."), lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            return path
        }
    }
}

public actor PrivacyCleaner {
    public init() {}

    /// Deletes the files of `items`. Items of a browser that is running are skipped, checked again here.
    public func clean(
        items: [PrivacyItem],
        sources: [PrivacySource],
        runningBundleIDs: Set<String>,
        homeDirectory: String = NSHomeDirectory(),
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil,
        restartSharedFileList: @Sendable () -> Void = PrivacyCleaner.restartSharedFileListDaemon
    ) async throws -> PrivacyCleanReport {
        let logger = try ActionLogger(operationName: "Privacy", isDryRun: dryRun, logsDirectory: logsDirectory)
        let home = PathPolicy.cleanLexicalPath(homeDirectory)
        let policy = PathPolicy(homeDirectory: home)
        let context = PathValidationContext.privacyData(allowedRoots: PrivacyCatalog.allowedRoots(home: home))
        let bundleIDBySource = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.bundleIdentifier) })

        var removed: [String] = []
        var skipped: [CleanupSkippedItem] = []
        var freed: Int64 = 0
        var touchedRecentItems = false

        for item in items {
            if let bundleID = bundleIDBySource[item.sourceID] ?? nil, runningBundleIDs.contains(bundleID) {
                let reason = "Quit the browser first; its files are in use."
                for path in item.paths {
                    await logger.log(action: "SKIPPED", path: path, reason: reason)
                }
                skipped.append(CleanupSkippedItem(path: item.paths.first ?? item.id, reason: reason))
                continue
            }
            var itemFailed = false
            for path in item.paths {
                let results = SafeFileOps.deleteSafely(path: path, contentsOnly: false, policy: policy, context: context, dryRun: dryRun)
                for result in results {
                    switch result.status {
                    case .deleted, .dryRun, .trashed:
                        await logger.log(action: "DELETED", path: result.path, bytes: result.bytesAffected, reason: result.reason)
                        freed += result.bytesAffected
                    case .skipped:
                        // A journal file that vanished on its own is not a failure.
                        if result.reason == "Item no longer exists." { continue }
                        itemFailed = true
                        var reason = result.reason ?? "Skipped"
                        if item.needsFullDiskAccess || reason.localizedCaseInsensitiveContains("not permitted") {
                            reason = "Needs Full Disk Access. Grant it to Mac Cleaner in System Settings → Privacy & Security."
                        }
                        await logger.log(action: "SKIPPED", path: result.path, reason: reason)
                        skipped.append(CleanupSkippedItem(path: result.path, reason: reason))
                    }
                }
            }
            if !itemFailed { removed.append(item.id) }
            if item.kind == .recentItems { touchedRecentItems = true }
        }

        // sharedfilelistd keeps the lists in memory and would write them back; it relaunches on demand.
        if touchedRecentItems && !dryRun {
            restartSharedFileList()
            await logger.log(action: "RESTART", path: "sharedfilelistd")
        }

        try await logger.logSummary("Removed \(removed.count) privacy item(s), \(skipped.count) skipped, \(freed) bytes")
        return PrivacyCleanReport(removedItemIDs: removed, freedBytes: freed, skipped: skipped, logFileURL: logger.logFileURL, isDryRun: dryRun)
    }

    public static let restartSharedFileListDaemon: @Sendable () -> Void = {
        _ = try? ProcessRunner.run("/usr/bin/killall", arguments: ["-u", NSUserName(), "sharedfilelistd"], captureStandardOutput: false, captureStandardError: false)
    }
}
