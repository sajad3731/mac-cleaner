import AppKit
import Foundation
import MacCleanerShared

/// Finds apps that were deleted without their leftovers (dragged to the Trash, or removed
/// by another tool), so the Uninstaller can offer what they left behind.
///
/// An app counts as removed only when all of these hold:
/// - its bundle ID shows up as app evidence in the user's Library: a data container in
///   `~/Library/Containers`, a `~/Library/Saved Application State/<id>.savedState`, or a
///   `~/Library/Preferences/<id>.plist` next to its own caches, support, or web data folder;
/// - no installed app has that ID, or is its parent or child (extensions, helpers);
/// - LaunchServices knows no app with that ID anywhere outside a Trash (this covers apps
///   on other volumes, inside other bundles, or in vendor folders);
/// - nothing with that ID is running, and it is not an Apple or Mac Cleaner ID.
/// App extension containers (`…ShareExtension`, `…widgetextension`) are folded into their
/// parent app's ID, so a removed Office app shows up once.
public struct RemovedAppFinder: Sendable {
    public let homeDirectory: String
    /// Returns where LaunchServices has an app with this bundle ID, or nil.
    public let locateApplication: @Sendable (String) -> URL?

    public init(
        homeDirectory: String = NSHomeDirectory(),
        locateApplication: @escaping @Sendable (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    ) {
        self.homeDirectory = PathPolicy.cleanLexicalPath(homeDirectory)
        self.locateApplication = locateApplication
    }

    private struct Candidate {
        var rawIDs: Set<String>
        var displayName: String?
    }

    static let genericNameComponents: Set<String> = [
        "mac", "macos", "osx", "desktop", "app", "application", "client", "browser", "main"
    ]

    public func findRemovedApps(
        installedApps: [InstalledApp],
        runningBundleIdentifiers: Set<String> = []
    ) -> [InstalledApp] {
        let installedIDs = Set(installedApps.compactMap { $0.bundleIdentifier?.lowercased() })
        let runningIDs = Set(runningBundleIdentifiers.map { $0.lowercased() })
        let library = "\(homeDirectory)/Library"

        // Root ID (lowercased) -> evidence.
        var candidates: [String: (id: String, candidate: Candidate)] = [:]
        func addEvidence(_ rawID: String, displayName: String?) {
            guard Self.isPlausibleBundleID(rawID) else { return }
            let root = Self.rootID(for: rawID)
            let key = root.lowercased()
            var entry = candidates[key] ?? (root, Candidate(rawIDs: [], displayName: nil))
            entry.candidate.rawIDs.insert(rawID)
            // A name read from the root's own container beats one from an extension's.
            if let displayName, entry.candidate.displayName == nil || rawID.caseInsensitiveCompare(root) == .orderedSame {
                entry.candidate.displayName = displayName
            }
            candidates[key] = entry
        }

        // 1. Data containers (sandboxed apps and their extensions).
        let containers = "\(library)/Containers"
        for name in directoryNames(containers) {
            let path = "\(containers)/\(name)"
            let metadata = "\(path)/.com.apple.containermanagerd.metadata.plist"
            let identifier = (NSDictionary(contentsOfFile: metadata)?["MCMMetadataIdentifier"] as? String) ?? name
            let shown = FileManager.default.displayName(atPath: path)
            let isRootContainer = identifier.caseInsensitiveCompare(Self.rootID(for: identifier)) == .orderedSame
            addEvidence(identifier, displayName: (shown != name && isRootContainer) ? shown : nil)
        }

        // 2. Saved window state: only GUI apps write it.
        for name in directoryNames("\(library)/Saved Application State") where name.hasSuffix(".savedState") {
            addEvidence(String(name.dropLast(".savedState".count)), displayName: nil)
        }

        // 3. Non-sandboxed apps: preferences plus a data folder named by the same ID.
        let dataFolders = ["Caches", "Application Support", "HTTPStorages", "WebKit"]
        for name in directoryNames("\(library)/Preferences") where name.hasSuffix(".plist") {
            let identifier = String(name.dropLast(".plist".count))
            let hasData = dataFolders.contains { folder in
                var st = stat()
                return lstat("\(library)/\(folder)/\(identifier)", &st) == 0
            }
            if hasData {
                addEvidence(identifier, displayName: nil)
            }
        }

        // Fold candidates into the shortest related ID (an app and its helpers or extensions).
        let sortedKeys = candidates.keys.sorted { $0.count < $1.count }
        var roots: [String: (id: String, candidate: Candidate)] = [:]
        for key in sortedKeys {
            guard let entry = candidates[key] else { continue }
            if let parentKey = roots.keys.first(where: { key.hasPrefix($0 + ".") }) {
                roots[parentKey]?.candidate.rawIDs.formUnion(entry.candidate.rawIDs)
                continue
            }
            roots[key] = entry
        }

        let trashedNames = namesOfTrashedApps()
        var removed: [InstalledApp] = []
        for (key, entry) in roots {
            let allIDs = Set(entry.candidate.rawIDs.map { $0.lowercased() } + [key])
            guard !allIDs.contains(where: { Self.isRelated($0, toAnyOf: installedIDs) || Self.isRelated($0, toAnyOf: runningIDs) }) else {
                continue
            }
            // Ask LaunchServices for the root and for every raw ID (a helper app may be the one still installed).
            let stillInstalled = ([entry.id] + entry.candidate.rawIDs).contains { identifier in
                guard let url = locateApplication(identifier) else { return false }
                return isLiveInstallation(url)
            }
            guard !stillInstalled else { continue }

            let name = trashedNames[key]
                ?? entry.candidate.displayName
                ?? Self.guessedName(for: entry.id)
            removed.append(
                InstalledApp(
                    name: name,
                    bundleFilename: name,
                    bundleIdentifier: entry.id,
                    version: "—",
                    bundleURL: URL(filePath: "/Applications/\(name).app", directoryHint: .isDirectory),
                    bundleSizeBytes: 0,
                    lastUsedDate: nil,
                    isAppStoreApp: false,
                    teamIdentifier: nil,
                    isRemoved: true
                )
            )
        }
        return removed.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Bundle ID (lowercased) to display name of apps lying in the user's Trash: a recently
    /// deleted app still carries its real name there.
    private func namesOfTrashedApps() -> [String: String] {
        let trash = "\(homeDirectory)/.Trash"
        var names: [String: String] = [:]
        for name in directoryNames(trash) where name.lowercased().hasSuffix(".app") {
            guard let bundle = Bundle(url: URL(filePath: "\(trash)/\(name)", directoryHint: .isDirectory)),
                  let identifier = bundle.bundleIdentifier else { continue }
            let info = bundle.infoDictionary ?? [:]
            let shown = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
                ?? String(name.dropLast(4))
            names[identifier.lowercased()] = shown
        }
        return names
    }

    /// LaunchServices may still remember an app that sits in the Trash or no longer exists.
    private func isLiveInstallation(_ url: URL) -> Bool {
        let path = PathPolicy.cleanLexicalPath(url.path)
        let components = path.split(separator: "/")
        if components.contains(".Trash") || components.contains(".Trashes") {
            return false
        }
        var st = stat()
        return lstat(path, &st) == 0
    }

    private func directoryNames(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") }
    }

    /// Reverse-DNS with at least three parts, safe characters, not Apple's or ours.
    static func isPlausibleBundleID(_ identifier: String) -> Bool {
        let lower = identifier.lowercased()
        let parts = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.allSatisfy({ !$0.isEmpty }), identifier.count <= 255 else { return false }
        guard !lower.hasPrefix("com.apple."), !lower.hasPrefix("group."),
              !isRelated(lower, toAnyOf: [AppConstants.bundleIdentifier.lowercased()]) else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")
        return lower.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// `com.vendor.App.ShareExtension` and `com.vendor.App.widgetextension` belong to `com.vendor.App`.
    public static func rootID(for identifier: String) -> String {
        let parts = identifier.split(separator: ".")
        guard parts.count >= 4, let last = parts.last?.lowercased() else { return identifier }
        let extensionMarkers = ["extension", "widget", "intents", "findersync", "quicklook", "thumbnail", "spotlight"]
        if extensionMarkers.contains(where: { last.contains($0) }) {
            return parts.dropLast().joined(separator: ".")
        }
        return identifier
    }

    /// Equal, or one is a dot-separated prefix of the other (an app and its helper or extension).
    static func isRelated(_ identifier: String, toAnyOf others: Set<String>) -> Bool {
        if others.contains(identifier) { return true }
        return others.contains { other in
            identifier.hasPrefix(other + ".") || other.hasPrefix(identifier + ".")
        }
    }

    /// `com.microsoft.onenote.mac` gives "Onenote"; `com.duckduckgo.macos.browser` gives "Duckduckgo".
    public static func guessedName(for identifier: String) -> String {
        let parts = identifier.split(separator: ".").dropFirst()
        let meaningful = parts.reversed().first { !genericNameComponents.contains($0.lowercased()) } ?? parts.last ?? Substring(identifier)
        let word = String(meaningful)
        return word.prefix(1).uppercased() + word.dropFirst()
    }
}
