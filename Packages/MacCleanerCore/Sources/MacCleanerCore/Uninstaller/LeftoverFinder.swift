import Foundation
import MacCleanerShared
import Synchronization

public protocol PackageReceiptProviding: Sendable {
    func allPackageIDs() -> [String]
}

/// Lists installed package receipts with `pkgutil --pkgs`.
public struct LivePackageReceiptProvider: PackageReceiptProviding {
    public init() {}

    public func allPackageIDs() -> [String] {
        guard let output = try? ProcessRunner.run("/usr/sbin/pkgutil", arguments: ["--pkgs"], captureStandardError: false),
              output.status == 0 else {
            return []
        }
        return output.standardOutputText
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Remembers another provider's receipt list for a short while. `pkgutil --pkgs` takes a few
/// hundred milliseconds and used to run again for every app the user selected.
public final class CachedPackageReceiptProvider: PackageReceiptProviding {
    private struct Entry {
        var ids: [String]
        var fetchedAt: Date
    }

    private let base: any PackageReceiptProviding
    private let lifetime: TimeInterval
    private let now: @Sendable () -> Date
    private let cache = Mutex<Entry?>(nil)

    public init(
        base: any PackageReceiptProviding = LivePackageReceiptProvider(),
        lifetime: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.base = base
        self.lifetime = lifetime
        self.now = now
    }

    public func allPackageIDs() -> [String] {
        let current = now()
        if let cached = cache.withLock({ $0 }), current.timeIntervalSince(cached.fetchedAt) < lifetime {
            return cached.ids
        }
        let ids = base.allPackageIDs()
        cache.withLock { $0 = Entry(ids: ids, fetchedAt: current) }
        return ids
    }

    /// Drops the cached list, for example after an uninstall forgot receipts.
    public func invalidate() {
        cache.withLock { $0 = nil }
    }
}

public struct LeftoverFinder: Sendable {
    public let homeDirectory: String
    public let systemLibraryDirectory: String
    public let packageReceiptProvider: any PackageReceiptProviding
    /// Folders scanned for companion bundles from the same developer.
    public let applicationDirectories: [String]
    /// Machine-wide vendor data roots (`/Users/Shared`).
    public let sharedDirectories: [String]

    /// - Parameters:
    ///   - applicationDirectories: defaults to `/Applications`, `/Applications/Utilities` and
    ///     `~/Applications` for the real `/Library`, and to none for a test fixture library.
    ///   - sharedDirectories: defaults to `/Users/Shared` for the real `/Library`, none otherwise.
    public init(
        homeDirectory: String = NSHomeDirectory(),
        systemLibraryDirectory: String = "/Library",
        packageReceiptProvider: any PackageReceiptProviding = LivePackageReceiptProvider(),
        applicationDirectories: [String]? = nil,
        sharedDirectories: [String]? = nil
    ) {
        let home = PathPolicy.cleanLexicalPath(homeDirectory)
        let sysLib = PathPolicy.cleanLexicalPath(systemLibraryDirectory)
        self.homeDirectory = home
        self.systemLibraryDirectory = sysLib
        self.packageReceiptProvider = packageReceiptProvider
        let isRealLibrary = sysLib == "/Library"
        self.applicationDirectories = (applicationDirectories
            ?? (isRealLibrary ? ["/Applications", "/Applications/Utilities", "\(home)/Applications"] : []))
            .map(PathPolicy.cleanLexicalPath)
        self.sharedDirectories = (sharedDirectories ?? (isRealLibrary ? PathPolicy.sharedVendorRoots : []))
            .map(PathPolicy.cleanLexicalPath)
    }

    public func findLeftovers(
        for app: InstalledApp,
        allInstalledApps: [InstalledApp]
    ) -> [LeftoverItem] {
        let policy = PathPolicy(homeDirectory: homeDirectory)
        let allowedUserRoots = policy.userAllowedUninstallerRoots
        let allowedSystemRoots = systemRootsForPolicy()

        var items: [LeftoverItem] = []
        var seenIDs = Set<String>()

        func appendIfUnique(_ item: LeftoverItem) {
            if seenIDs.insert(item.id).inserted {
                items.append(item)
            }
        }

        let userLib = "\(homeDirectory)/Library"
        let groupContainersDir = "\(userLib)/Group Containers"
        let applicationScriptsDir = "\(userLib)/Application Scripts"
        let otherInstalledApps = allInstalledApps.filter { $0.bundleURL != app.bundleURL }
        /// Team IDs seen in `<TEAMID>.<bundleID>…` names; tells a removed app's team.
        var teamsFromNames = Set<String>()
        let exactNames = Array(
            Set([app.name, app.bundleFilename].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        ).filter { !$0.isEmpty }

        if let bundleID = app.bundleIdentifier, !bundleID.isEmpty {
            let siblingIDs = Self.moreSpecificBundleIDs(than: bundleID, in: otherInstalledApps)
            func isClaimed(_ name: String) -> Bool {
                siblingIDs.contains { matchesFullIdentifierToken(name.lowercased(), identifier: $0) }
            }

            // 1. Exact Bundle ID paths (High confidence)
            let highExactPaths: [(LeftoverCategory, LeftoverKind, String)] = [
                (.applicationSupport, .userApplicationSupport, "\(userLib)/Application Support/\(bundleID)"),
                (.cachesAndWebData, .userCaches, "\(userLib)/Caches/\(bundleID)"),
                (.cachesAndWebData, .userHTTPStorages, "\(userLib)/HTTPStorages/\(bundleID)"),
                (.cachesAndWebData, .userCookies, "\(userLib)/HTTPStorages/\(bundleID).binarycookies"),
                (.cachesAndWebData, .userWebKit, "\(userLib)/WebKit/\(bundleID)"),
                (.cachesAndWebData, .userCookies, "\(userLib)/Cookies/\(bundleID).binarycookies"),
                (.preferencesAndState, .userPreferences, "\(userLib)/Preferences/\(bundleID).plist"),
                (.preferencesAndState, .userSavedState, "\(userLib)/Saved Application State/\(bundleID).savedState"),
                (.logs, .userLogs, "\(userLib)/Logs/\(bundleID)")
            ]

            for (cat, kind, path) in highExactPaths {
                if let item = makeFileLeftover(
                    appID: app.id,
                    category: cat,
                    kind: kind,
                    confidence: .high,
                    requiresHelper: false,
                    path: path,
                    policy: policy,
                    allowedRoots: allowedUserRoots
                ) {
                    appendIfUnique(item)
                }
            }

            // 2. ~/Library/Preferences/ByHost/<bundleID>.*.plist
            let byHostDir = "\(userLib)/Preferences/ByHost"
            for child in listDirectChildren(of: byHostDir) {
                let filename = child.lastPathComponent
                if filename.hasPrefix("\(bundleID).") && filename.hasSuffix(".plist") && !isClaimed(filename) {
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .preferencesAndState,
                        kind: .userByHostPreferences,
                        confidence: .high,
                        requiresHelper: false,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedUserRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            // 3. ~/Library/Containers/<bundleID> and <bundleID>.* extension containers
            let containersDir = "\(userLib)/Containers"
            for child in listDirectChildren(of: containersDir) {
                let filename = child.lastPathComponent
                if (filename == bundleID || filename.hasPrefix("\(bundleID).")) && !isClaimed(filename) {
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .containers,
                        kind: .userContainer,
                        confidence: .high,
                        requiresHelper: false,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedUserRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            // 3b. ~/Library/Application Scripts/<bundleID> and <bundleID>.* (every sandboxed app has one)
            let scriptsDir = "\(userLib)/Application Scripts"
            for child in listDirectChildren(of: scriptsDir) {
                let filename = child.lastPathComponent
                if (filename == bundleID || filename.hasPrefix("\(bundleID).")) && !isClaimed(filename) {
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .containers,
                        kind: .userApplicationScripts,
                        confidence: .high,
                        requiresHelper: false,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedUserRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            // 3c. ~/Library/Group Containers/group.<bundleID> and group.<bundleID>.*
            let groupDir = "\(userLib)/Group Containers"
            let groupID = "group.\(bundleID)"
            for child in listDirectChildren(of: groupDir) {
                let filename = child.lastPathComponent
                if (filename == groupID || filename.hasPrefix("\(groupID).")) && !isClaimed(filename) {
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .containers,
                        kind: .userGroupContainer,
                        confidence: .high,
                        requiresHelper: false,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedUserRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            // 3d. <TEAMID>.<bundleID> and <TEAMID>.<bundleID>.* group containers and their
            // Application Scripts folders, unless another installed app declares that group.
            for (directory, kind) in [(groupContainersDir, LeftoverKind.userGroupContainer), (applicationScriptsDir, .userApplicationScripts)] {
                for child in listDirectChildren(of: directory) {
                    let filename = child.lastPathComponent
                    guard let (team, suffix) = Self.splitTeamPrefixedName(filename),
                          suffix == bundleID || suffix.hasPrefix("\(bundleID)."),
                          !isClaimed(filename) else { continue }
                    teamsFromNames.insert(team)
                    guard !otherInstalledApps.contains(where: { $0.applicationGroups.contains(filename) }) else { continue }
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .containers,
                        kind: kind,
                        confidence: .high,
                        requiresHelper: false,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedUserRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            // 4. ~/Library/LaunchAgents/*<bundleID>*.plist
            let userAgentsDir = "\(userLib)/LaunchAgents"
            for child in listDirectChildren(of: userAgentsDir) {
                let filename = child.lastPathComponent
                if filename.hasSuffix(".plist") && matchesFullIdentifierToken(filename, identifier: bundleID) && !isClaimed(filename) {
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .launchItems,
                        kind: .userLaunchAgent,
                        confidence: .high,
                        requiresHelper: false,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedUserRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            // 5. Root-level LaunchAgents, LaunchDaemons, PrivilegedHelperTools, Application Support (requires helper)
            for child in listDirectChildren(of: "\(systemLibraryDirectory)/LaunchAgents") {
                let filename = child.lastPathComponent
                if filename.hasSuffix(".plist") && matchesFullIdentifierToken(filename, identifier: bundleID) && !isClaimed(filename) {
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .launchItems,
                        kind: .systemLaunchAgent,
                        confidence: .high,
                        requiresHelper: true,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedSystemRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            for child in listDirectChildren(of: "\(systemLibraryDirectory)/LaunchDaemons") {
                let filename = child.lastPathComponent
                if filename.hasSuffix(".plist") && matchesFullIdentifierToken(filename, identifier: bundleID) && !isClaimed(filename) {
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .launchItems,
                        kind: .systemLaunchDaemon,
                        confidence: .high,
                        requiresHelper: true,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedSystemRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            for child in listDirectChildren(of: "\(systemLibraryDirectory)/PrivilegedHelperTools") {
                let filename = child.lastPathComponent
                if (filename == bundleID || filename.hasPrefix("\(bundleID).")) && !isClaimed(filename) {
                    if let item = makeFileLeftover(
                        appID: app.id,
                        category: .launchItems,
                        kind: .systemPrivilegedHelper,
                        confidence: .high,
                        requiresHelper: true,
                        path: child.path,
                        policy: policy,
                        allowedRoots: allowedSystemRoots
                    ) {
                        appendIfUnique(item)
                    }
                }
            }

            if let sysSupportByID = makeFileLeftover(
                appID: app.id,
                category: .applicationSupport,
                kind: .systemApplicationSupport,
                confidence: .high,
                requiresHelper: true,
                path: "\(systemLibraryDirectory)/Application Support/\(bundleID)",
                policy: policy,
                allowedRoots: allowedSystemRoots
            ) {
                appendIfUnique(sysSupportByID)
            }

            // 6. Package receipts matching bundle ID prefix
            for pkgID in packageReceiptProvider.allPackageIDs() {
                if (pkgID == bundleID || pkgID.hasPrefix("\(bundleID).")) && !isClaimed(pkgID) {
                    appendIfUnique(
                        LeftoverItem(
                            appID: app.id,
                            category: .packageReceipts,
                            kind: .packageReceipt,
                            confidence: .high,
                            requiresHelper: true,
                            displayName: pkgID,
                            path: pkgID,
                            packageID: pkgID,
                            sizeBytes: 0,
                            isSelected: true
                        )
                    )
                }
            }
        }

        // 7. Exact app name matches (Low confidence, unchecked by default)
        for name in exactNames where name != app.bundleIdentifier {
            let nameCandidates: [(LeftoverCategory, LeftoverKind, Bool, String, [String])] = [
                (.applicationSupport, .userApplicationSupport, false, "\(userLib)/Application Support/\(name)", allowedUserRoots),
                (.logs, .userLogs, false, "\(userLib)/Logs/\(name)", allowedUserRoots),
                (.applicationSupport, .systemApplicationSupport, true, "\(systemLibraryDirectory)/Application Support/\(name)", allowedSystemRoots)
            ]
            for (cat, kind, needsHelper, path, roots) in nameCandidates {
                if let item = makeFileLeftover(
                    appID: app.id,
                    category: cat,
                    kind: kind,
                    confidence: .low,
                    requiresHelper: needsHelper,
                    path: path,
                    policy: policy,
                    allowedRoots: roots
                ) {
                    appendIfUnique(item)
                }
            }
        }

        // 8. ~/Library/Group Containers/<teamID>.* (and the matching Application Scripts folders) ONLY if
        // no other installed app from the same team exists and the name does not belong to another
        // installed app's bundle ID or application-groups entitlement. A removed app has no signature;
        // its team comes from `<TEAMID>.<bundleID>` names found above.
        let effectiveTeamID = app.teamIdentifier
            ?? app.entitlementTeamIdentifier
            ?? (teamsFromNames.count == 1 ? teamsFromNames.first : nil)
        if let teamID = effectiveTeamID, !teamID.isEmpty {
            let otherAppsShareTeam = otherInstalledApps.contains { other in
                other.teamIdentifier == teamID || other.entitlementTeamIdentifier == teamID
            }
            if !otherAppsShareTeam {
                for (directory, kind) in [(groupContainersDir, LeftoverKind.userGroupContainer), (applicationScriptsDir, .userApplicationScripts)] {
                    for child in listDirectChildren(of: directory) {
                        let filename = child.lastPathComponent
                        guard filename.hasPrefix("\(teamID).") else { continue }
                        let suffix = String(filename.dropFirst(teamID.count + 1))
                        let claimedByOtherApp = otherInstalledApps.contains { other in
                            if other.applicationGroups.contains(filename) {
                                return true
                            }
                            if let otherBundleID = other.bundleIdentifier, !otherBundleID.isEmpty {
                                return suffix == otherBundleID || suffix.hasPrefix("\(otherBundleID).")
                            }
                            return false
                        }
                        guard !claimedByOtherApp else { continue }

                        if let item = makeFileLeftover(
                            appID: app.id,
                            category: .containers,
                            kind: kind,
                            confidence: .low,
                            requiresHelper: false,
                            path: child.path,
                            policy: policy,
                            allowedRoots: allowedUserRoots
                        ) {
                            appendIfUnique(item)
                        }
                    }
                }
            }
        }

        // 9. Every group container's Application Scripts folder of the same name goes with it,
        // at the same confidence (sandboxed apps get one per group they use).
        for container in items where container.kind == .userGroupContainer {
            let scripts = "\(applicationScriptsDir)/\((container.path as NSString).lastPathComponent)"
            if let item = makeFileLeftover(
                appID: app.id,
                category: .containers,
                kind: .userApplicationScripts,
                confidence: container.confidence,
                requiresHelper: false,
                path: scripts,
                policy: policy,
                allowedRoots: allowedUserRoots
            ) {
                appendIfUnique(item)
            }
        }

        appendRelatedVendorItems(
            for: app,
            allInstalledApps: allInstalledApps,
            policy: policy,
            allowedUserRoots: allowedUserRoots,
            allowedSystemRoots: allowedSystemRoots,
            items: &items,
            seenIDs: &seenIDs
        )

        return items.sorted {
            if $0.confidence != $1.confidence {
                return $0.confidence > $1.confidence
            }
            if $0.category != $1.category {
                return $0.category.title < $1.category.title
            }
            return $0.sizeBytes > $1.sizeBytes
        }
    }

    private func systemRootsForPolicy() -> [String] {
        if systemLibraryDirectory == "/Library" {
            return PathPolicy.systemAllowedUninstallerRoots
        }
        return [
            "\(systemLibraryDirectory)/LaunchAgents",
            "\(systemLibraryDirectory)/LaunchDaemons",
            "\(systemLibraryDirectory)/PrivilegedHelperTools",
            "\(systemLibraryDirectory)/Application Support"
        ]
    }

    func makeFileLeftover(
        appID: String,
        category: LeftoverCategory,
        kind: LeftoverKind,
        confidence: LeftoverConfidence,
        requiresHelper: Bool,
        path: String,
        policy: PathPolicy,
        allowedRoots: [String],
        context: PathValidationContext? = nil
    ) -> LeftoverItem? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        guard !isSymbolicLink(atPath: path) else { return nil }
        let validationContext = context ?? .cleanupOrLeftover(allowedRoots: allowedRoots)
        guard (try? policy.validate(path: path, context: validationContext)) != nil else {
            return nil
        }

        let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
        return LeftoverItem(
            appID: appID,
            category: category,
            kind: kind,
            confidence: confidence,
            // Root-owned items anywhere (also in the home folder) need administrator rights.
            requiresHelper: requiresHelper || SafeFileOps.requiresPrivilegeToMove(atPath: path),
            displayName: (path as NSString).lastPathComponent,
            path: path,
            sizeBytes: size,
            isSelected: confidence == .high
        )
    }

    /// Splits `HKE973VLUW.com.vendor.app` into the 10-character Apple team ID and the rest.
    public static func splitTeamPrefixedName(_ name: String) -> (team: String, suffix: String)? {
        guard let dot = name.firstIndex(of: ".") else { return nil }
        let team = name[..<dot]
        let suffix = name[name.index(after: dot)...]
        guard team.count == 10, !suffix.isEmpty,
              team.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) || ("0"..."9").contains($0) }) else {
            return nil
        }
        return (String(team), String(suffix))
    }

    /// Bundle IDs (lowercased) of other installed apps that extend this one: `com.google.Chrome.canary`
    /// for `com.google.Chrome`. Their files match this app's `<bundleID>.*` patterns but are not its leftovers.
    static func moreSpecificBundleIDs(than bundleID: String, in otherApps: [InstalledApp]) -> [String] {
        let prefix = bundleID.lowercased() + "."
        return otherApps.compactMap { $0.bundleIdentifier?.lowercased() }.filter { $0.hasPrefix(prefix) }
    }

    func matchesFullIdentifierToken(_ filename: String, identifier: String) -> Bool {
        // Matches "<bundleID>.plist" or "<prefix>.<bundleID>.plist" or "<bundleID>.helper.plist",
        // never matching substrings shorter than the full bundle identifier.
        let base = filename.hasSuffix(".plist") ? String(filename.dropLast(6)) : filename
        if base == identifier { return true }
        if base.hasPrefix("\(identifier).") { return true }
        if base.hasSuffix(".\(identifier)") { return true }
        if base.contains(".\(identifier).") { return true }
        return false
    }

    /// Children spelled under `dirPath` exactly as given. `contentsOfDirectory(at:)` would
    /// resolve symlinked parents (`/tmp` to `/private/tmp`), so paths would stop matching their roots.
    func listDirectChildren(of dirPath: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dirPath)) ?? []
        let base = PathPolicy.cleanLexicalPath(dirPath)
        return names.sorted().map { URL(filePath: "\(base)/\($0)") }
    }

    func isSymbolicLink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }
}
