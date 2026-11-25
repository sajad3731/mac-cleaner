import Foundation
import MacCleanerShared
import Security

public struct AppInventory: Sendable {
    public let applicationRoots: [String]
    public let useSpotlight: Bool

    public init(
        homeDirectory: String = NSHomeDirectory(),
        applicationRoots: [String]? = nil,
        useSpotlight: Bool = true
    ) {
        if let applicationRoots {
            self.applicationRoots = applicationRoots.map(PathPolicy.cleanLexicalPath)
        } else {
            self.applicationRoots = [
                "/Applications",
                PathPolicy.cleanLexicalPath("\(homeDirectory)/Applications")
            ]
        }
        self.useSpotlight = useSpotlight
    }

    public func discoverApplications() async -> [InstalledApp] {
        var lastUsedByPath: [String: Date] = [:]
        var discoveredURLs: [URL] = []

        if useSpotlight {
            let spotlightHits = await querySpotlightApplications(scopes: applicationRoots)
            for hit in spotlightHits {
                let clean = PathPolicy.cleanLexicalPath(hit.url.path)
                discoveredURLs.append(URL(filePath: clean, directoryHint: .isDirectory))
                if let lastUsed = hit.lastUsedDate {
                    lastUsedByPath[clean] = lastUsed
                }
            }
        }

        // Fallback (and merge) direct filesystem scan if Spotlight is disabled or returned nothing.
        if discoveredURLs.isEmpty {
            discoveredURLs = scanDirectoriesDirectly(roots: applicationRoots)
        } else {
            // Merge any newly added apps not yet indexed by Spotlight.
            let knownPaths = Set(discoveredURLs.map { PathPolicy.cleanLexicalPath($0.path) })
            for url in scanDirectoriesDirectly(roots: applicationRoots) {
                let clean = PathPolicy.cleanLexicalPath(url.path)
                if !knownPaths.contains(clean) {
                    discoveredURLs.append(url)
                }
            }
        }

        // Deduplicate by resolved path while keeping original path for display.
        var seenResolved = Set<String>()
        var uniqueURLs: [URL] = []
        for url in discoveredURLs {
            let resolved = url.resolvingSymlinksInPath().path
            if seenResolved.insert(resolved).inserted {
                uniqueURLs.append(url)
            }
        }

        var results: [InstalledApp] = []
        await withTaskGroup(of: InstalledApp?.self) { group in
            for url in uniqueURLs {
                let cleanPath = PathPolicy.cleanLexicalPath(url.path)
                let spotlightDate = lastUsedByPath[cleanPath]
                group.addTask {
                    if Task.isCancelled { return nil }
                    return inspectApplication(at: url, lastUsedOverride: spotlightDate)
                }
            }
            for await app in group {
                if let app {
                    results.append(app)
                }
            }
        }

        return results.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    public func inspectApplication(at bundleURL: URL, lastUsedOverride: Date? = nil) -> InstalledApp? {
        guard bundleURL.pathExtension.lowercased() == "app" else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundleURL.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        let resolvedPath = bundleURL.resolvingSymlinksInPath().path
        if isProtectedAppleApp(bundleURL: bundleURL, resolvedPath: resolvedPath) {
            return nil
        }

        guard let bundle = Bundle(url: bundleURL) else { return nil }
        let bundleID = bundle.bundleIdentifier

        // Never allow uninstalling Mac Cleaner itself.
        if bundleID == AppConstants.bundleIdentifier {
            return nil
        }

        let info = bundle.infoDictionary ?? [:]
        let filenameBase = bundleURL.deletingPathExtension().lastPathComponent
        let displayName = (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? filenameBase

        let shortVersion = info["CFBundleShortVersionString"] as? String
        let buildVersion = info["CFBundleVersion"] as? String
        let version: String
        if let shortVersion, !shortVersion.isEmpty {
            version = shortVersion
        } else if let buildVersion, !buildVersion.isEmpty {
            version = buildVersion
        } else {
            version = "—"
        }

        let receiptURL = bundleURL.appendingPathComponent("Contents/_MASReceipt/receipt")
        let isMAS = FileManager.default.fileExists(atPath: receiptURL.path)
        let signing = extractSigningMetadata(bundleURL: bundleURL)
        let sizeBytes = (try? SafeFileOps.allocatedSize(atPath: bundleURL.path)) ?? 0

        let lastUsed = lastUsedOverride ?? (try? bundleURL.resourceValues(forKeys: [.contentAccessDateKey]).contentAccessDate)

        return InstalledApp(
            name: displayName,
            bundleFilename: filenameBase,
            bundleIdentifier: bundleID,
            version: version,
            bundleURL: bundleURL,
            bundleSizeBytes: sizeBytes,
            lastUsedDate: lastUsed,
            isAppStoreApp: isMAS,
            teamIdentifier: signing.teamID,
            entitlementTeamIdentifier: signing.entitlementTeamID,
            applicationGroups: signing.applicationGroups,
            requiresAdminToRemove: SafeFileOps.requiresPrivilegeToMove(atPath: bundleURL.path)
        )
    }

    private func isProtectedAppleApp(bundleURL: URL, resolvedPath: String) -> Bool {
        // Sealed system volume and /System/Cryptexes or /System/Applications.
        if resolvedPath.hasPrefix("/System/") || resolvedPath == "/System" {
            return true
        }

        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else {
            return false
        }

        var appleRequirement: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple" as CFString, SecCSFlags(), &appleRequirement) == errSecSuccess,
              let appleRequirement else {
            return false
        }

        let status = SecStaticCodeCheckValidity(
            staticCode,
            SecCSFlags(rawValue: kSecCSDoNotValidateResources),
            appleRequirement
        )
        return status == errSecSuccess
    }

    private func extractSigningMetadata(bundleURL: URL) -> (
        teamID: String?,
        entitlementTeamID: String?,
        applicationGroups: [String]
    ) {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else {
            return (nil, nil, [])
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        ) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return (nil, nil, [])
        }

        let rawTeam = info[kSecCodeInfoTeamIdentifier as String] as? String
        let teamID = (rawTeam?.isEmpty == false) ? rawTeam : nil

        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let groups = entitlements?["com.apple.security.application-groups"] as? [String] ?? []

        var entitlementTeamID: String? = entitlements?["com.apple.developer.team-identifier"] as? String
        if entitlementTeamID == nil,
           let appID = entitlements?["com.apple.application-identifier"] as? String,
           let dotIndex = appID.firstIndex(of: ".") {
            let prefix = String(appID[..<dotIndex])
            if !prefix.isEmpty {
                entitlementTeamID = prefix
            }
        }
        return (teamID, entitlementTeamID, groups)
    }

    private func scanDirectoriesDirectly(roots: [String]) -> [URL] {
        var found: [URL] = []
        let fm = FileManager.default
        for root in roots {
            let rootURL = URL(filePath: root, directoryHint: .isDirectory)
            guard fm.fileExists(atPath: root) else { continue }
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            while let url = enumerator.nextObject() as? URL {
                if Task.isCancelled { break }
                if url.pathExtension.lowercased() == "app" {
                    found.append(url)
                    enumerator.skipDescendants()
                }
            }
        }
        return found
    }

    private struct SpotlightHit: Sendable {
        let url: URL
        let lastUsedDate: Date?
    }

    @MainActor
    private final class SpotlightQueryCoordinator {
        private let query = NSMetadataQuery()
        private var observer: NSObjectProtocol?
        private var hasFinished = false
        private var continuation: CheckedContinuation<[SpotlightHit], Never>?

        func run(scopes: [String]) async -> [SpotlightHit] {
            query.predicate = NSPredicate(format: "kMDItemContentType == %@", "com.apple.application-bundle")
            query.searchScopes = scopes.map { URL(filePath: $0, directoryHint: .isDirectory) }

            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.observer = NotificationCenter.default.addObserver(
                    forName: .NSMetadataQueryDidFinishGathering,
                    object: query,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.finish()
                    }
                }
                query.start()

                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2.5))
                    self?.finish()
                }
            }
        }

        private func finish() {
            guard !hasFinished else { return }
            hasFinished = true
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            query.stop()

            var hits: [SpotlightHit] = []
            query.disableUpdates()
            for index in 0..<query.resultCount {
                if let item = query.result(at: index) as? NSMetadataItem,
                   let path = item.value(forAttribute: kMDItemPath as String) as? String {
                    let lastUsed = item.value(forAttribute: kMDItemLastUsedDate as String) as? Date
                    hits.append(
                        SpotlightHit(
                            url: URL(filePath: path, directoryHint: .isDirectory),
                            lastUsedDate: lastUsed
                        )
                    )
                }
            }
            query.enableUpdates()
            continuation?.resume(returning: hits)
            continuation = nil
        }
    }

    private func querySpotlightApplications(scopes: [String]) async -> [SpotlightHit] {
        let existingScopes = scopes.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existingScopes.isEmpty else { return [] }
        return await MainActor.run {
            SpotlightQueryCoordinator()
        }.run(scopes: existingScopes)
    }
}
