import AppKit
import Darwin
import Foundation
import MacCleanerShared

public struct RunningAppSnapshot: Sendable {
    public let bundleIdentifiers: Set<String>
    public let appNames: Set<String>

    public init(bundleIdentifiers: Set<String> = [], appNames: Set<String> = []) {
        self.bundleIdentifiers = Set(bundleIdentifiers.map { $0.lowercased() })
        self.appNames = Set(appNames.map { $0.lowercased() })
    }

    @MainActor
    public static func current() -> RunningAppSnapshot {
        var ids = Set<String>()
        var names = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            if let bundleID = app.bundleIdentifier {
                ids.insert(bundleID.lowercased())
            }
            if let localizedName = app.localizedName {
                names.insert(localizedName.lowercased())
            }
            if let execName = app.executableURL?.deletingPathExtension().lastPathComponent {
                names.insert(execName.lowercased())
            }
        }
        return RunningAppSnapshot(bundleIdentifiers: ids, appNames: names)
    }

    public func matches(name: String, bundleIdentifier: String?) -> Bool {
        if let bundleIdentifier, bundleIdentifiers.contains(bundleIdentifier.lowercased()) {
            return true
        }
        let lowerName = name.lowercased()
        if bundleIdentifiers.contains(lowerName) || appNames.contains(lowerName) {
            return true
        }
        // Vendor-named cache folders (e.g. ~/Library/Caches/Google holds Chrome's cache).
        if let prefixes = Self.vendorCacheFolderBundlePrefixes[lowerName] {
            return bundleIdentifiers.contains { running in
                prefixes.contains { running.hasPrefix($0) }
            }
        }
        return false
    }

    /// Cache folders named after a vendor rather than an app, mapped to the
    /// bundle ID prefixes of the apps that write into them (all lowercased).
    static let vendorCacheFolderBundlePrefixes: [String: [String]] = [
        "google": ["com.google."],
        "mozilla": ["org.mozilla."],
        "firefox": ["org.mozilla."],
        "bravesoftware": ["com.brave."],
        "microsoft": ["com.microsoft."],
        "microsoft edge": ["com.microsoft.edgemac"],
        "vivaldi": ["com.vivaldi."],
        "com.operasoftware.opera": ["com.operasoftware."],
        "jetbrains": ["com.jetbrains."],
        "adobe": ["com.adobe."],
        "zoom.us": ["us.zoom."],
        "telegram desktop": ["com.tdesktop.", "ru.keepcoder.telegram"],
        "discord": ["com.hnc.discord"],
        "spotify": ["com.spotify."]
    ]
}

public struct UnavailableSimulatorsSummary: Sendable, Equatable {
    public let count: Int
    public let estimatedBytes: Int64

    public init(count: Int, estimatedBytes: Int64) {
        self.count = count
        self.estimatedBytes = estimatedBytes
    }
}

public protocol SimctlProviding: Sendable {
    func findUnavailableSimulators(homeDirectory: String) -> UnavailableSimulatorsSummary
    func deleteUnavailableSimulators() throws -> Int
}

public struct LiveSimctlProvider: SimctlProviding {
    public init() {}

    public func findUnavailableSimulators(homeDirectory: String) -> UnavailableSimulatorsSummary {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "list", "devices", "unavailable", "-j"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()

        do {
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let devicesByRuntime = json["devices"] as? [String: [[String: Any]]] else {
                return UnavailableSimulatorsSummary(count: 0, estimatedBytes: 0)
            }

            var unavailableUDIDs: [String] = []
            for devices in devicesByRuntime.values {
                for device in devices {
                    let isAvailable = device["isAvailable"] as? Bool ?? true
                    if !isAvailable, let udid = device["udid"] as? String {
                        unavailableUDIDs.append(udid)
                    }
                }
            }

            guard !unavailableUDIDs.isEmpty else {
                return UnavailableSimulatorsSummary(count: 0, estimatedBytes: 0)
            }

            var totalBytes: Int64 = 0
            let devicesRoot = "\(homeDirectory)/Library/Developer/CoreSimulator/Devices"
            for udid in unavailableUDIDs {
                let devicePath = "\(devicesRoot)/\(udid)"
                if let size = try? SafeFileOps.allocatedSize(atPath: devicePath) {
                    totalBytes += size
                }
            }
            return UnavailableSimulatorsSummary(count: unavailableUDIDs.count, estimatedBytes: totalBytes)
        } catch {
            return UnavailableSimulatorsSummary(count: 0, estimatedBytes: 0)
        }
    }

    public func deleteUnavailableSimulators() throws -> Int {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "delete", "unavailable"]
        let stderr = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderr
        try process.run()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "MacCleanerSimctl", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: (msg?.isEmpty == false ? msg! : "xcrun simctl exited with code \(process.terminationStatus)")
            ])
        }
        return 1
    }
}

public struct CleanupEnvironment: Sendable {
    public let homeDirectory: String
    public let systemLibraryDirectory: String
    public let privateVarLogDirectory: String
    public let darwinUserCacheDirectory: String?
    public let scanMountedVolumeTrashes: Bool
    public let uid: UInt32
    public let now: Date
    public let settings: AppSettingsSnapshot
    public let runningApps: RunningAppSnapshot
    public let hasFullDiskAccess: Bool
    public let helperStatus: HelperStatus
    public let simctlProvider: any SimctlProviding
    public let zipInstallerInspector: @Sendable (String) -> Bool
    public let environmentVariables: [String: String]

    public init(
        homeDirectory: String = NSHomeDirectory(),
        systemLibraryDirectory: String = "/Library",
        privateVarLogDirectory: String = "/private/var/log",
        darwinUserCacheDirectory: String? = PathPolicy.darwinUserCacheDirectory(),
        scanMountedVolumeTrashes: Bool = true,
        uid: UInt32 = getuid(),
        now: Date = Date(),
        settings: AppSettingsSnapshot,
        runningApps: RunningAppSnapshot,
        hasFullDiskAccess: Bool,
        helperStatus: HelperStatus,
        simctlProvider: any SimctlProviding = LiveSimctlProvider(),
        zipInstallerInspector: @escaping @Sendable (String) -> Bool = CleanupRuleEvaluator.defaultZipContainsInstaller,
        environmentVariables: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.homeDirectory = PathPolicy.cleanLexicalPath(homeDirectory)
        self.systemLibraryDirectory = PathPolicy.cleanLexicalPath(systemLibraryDirectory)
        self.privateVarLogDirectory = PathPolicy.cleanLexicalPath(privateVarLogDirectory)
        self.darwinUserCacheDirectory = darwinUserCacheDirectory.map(PathPolicy.cleanLexicalPath)
        self.scanMountedVolumeTrashes = scanMountedVolumeTrashes
        self.uid = uid
        self.now = now
        self.settings = settings
        self.runningApps = runningApps
        self.hasFullDiskAccess = hasFullDiskAccess
        self.helperStatus = helperStatus
        self.simctlProvider = simctlProvider
        self.zipInstallerInspector = zipInstallerInspector
        self.environmentVariables = environmentVariables
    }
}

public enum CleanupRuleEvaluator {
    public static func evaluate(
        categoryID: CleanupCategoryID,
        env: CleanupEnvironment
    ) -> CleanupCategoryResult {
        let policy = PathPolicy(homeDirectory: env.homeDirectory)
        let allowedRoots = policy.userAllowedCleanupRoots

        switch categoryID {
        case .userCaches:
            return scanUserCaches(env: env, policy: policy, allowedRoots: allowedRoots)
        case .userLogs:
            return scanUserLogs(env: env, policy: policy, allowedRoots: allowedRoots)
        case .temporaryCaches:
            return scanTemporaryCaches(env: env, policy: policy, allowedRoots: allowedRoots)
        case .xcodeJunk:
            return scanXcodeJunk(env: env, policy: policy, allowedRoots: allowedRoots)
        case .xcodeArchives:
            return scanXcodeArchives(env: env, policy: policy, allowedRoots: allowedRoots)
        case .developerCaches:
            return scanDeveloperCaches(env: env, policy: policy, allowedRoots: allowedRoots)
        case .mailDownloads:
            return scanMailDownloads(env: env, policy: policy, allowedRoots: allowedRoots)
        case .oldInstallers:
            return scanOldInstallers(env: env, policy: policy, allowedRoots: allowedRoots)
        case .trash:
            return scanTrash(env: env, policy: policy, allowedRoots: allowedRoots)
        case .systemCaches:
            return scanSystemCaches(env: env, policy: policy)
        case .systemLogs:
            return scanSystemLogs(env: env, policy: policy)
        }
    }

    // MARK: - User Caches

    private static let developerCacheNamesInLibraryCaches: Set<String> = [
        "Homebrew",
        "Yarn",
        "CocoaPods",
        "pip",
        "pnpm",
        "go-build"
    ]

    private static func scanUserCaches(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        let cachesRoot = "\(env.homeDirectory)/Library/Caches"
        guard let children = listDirectChildren(of: cachesRoot) else {
            return CleanupCategoryResult(id: .userCaches, items: [])
        }

        var items: [CleanupItem] = []
        for childURL in children {
            if Task.isCancelled { break }
            let path = childURL.path
            let name = childURL.lastPathComponent

            // Never clean Mac Cleaner itself, and avoid double-counting Developer Caches.
            if name == AppConstants.bundleIdentifier || name == AppConstants.displayName || name == "MacCleaner" {
                continue
            }
            if developerCacheNamesInLibraryCaches.contains(name) {
                continue
            }

            // Skip running app caches when setting is enabled.
            if env.settings.skipRunningAppCaches, env.runningApps.matches(name: name, bundleIdentifier: name) {
                continue
            }

            if isExcluded(path: path, bundleID: name, exclusions: env.settings.exclusions) {
                continue
            }

            // Skip symlinks and denied paths.
            guard !isSymbolicLink(atPath: path),
                  (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                continue
            }

            let isDir = isDirectory(atPath: path)
            let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
            guard size > 0 else { continue }

            let modDate = SafeFileOps.modificationDate(at: childURL)
            items.append(
                CleanupItem(
                    categoryID: .userCaches,
                    displayName: name,
                    path: path,
                    sizeBytes: size,
                    modifiedDate: modDate,
                    action: isDir ? .permanentDeleteContents : .permanentDelete,
                    bundleIdentifier: name,
                    isSelected: CleanupCategoryID.userCaches.defaultChecked
                )
            )
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .userCaches, items: items)
    }

    // MARK: - User Logs

    private static func scanUserLogs(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        let logsRoot = "\(env.homeDirectory)/Library/Logs"
        let cutoff = env.now.addingTimeInterval(-Double(env.settings.logAgeThresholdDays) * 86_400)
        var items: [CleanupItem] = []

        if let children = listDirectChildren(of: logsRoot) {
            for childURL in children {
                if Task.isCancelled { break }
                let path = childURL.path
                let name = childURL.lastPathComponent

                // Keep our own logs and inspect DiagnosticReports separately.
                if name == AppConstants.logsDirectoryName || name == "DiagnosticReports" {
                    continue
                }
                if isExcluded(path: path, bundleID: name, exclusions: env.settings.exclusions) {
                    continue
                }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }

                let modDate = SafeFileOps.modificationDate(at: childURL)
                guard let modDate, modDate < cutoff else { continue }

                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                guard size > 0 else { continue }

                items.append(
                    CleanupItem(
                        categoryID: .userLogs,
                        displayName: name,
                        path: path,
                        sizeBytes: size,
                        modifiedDate: modDate,
                        action: .permanentDelete,
                        isSelected: CleanupCategoryID.userLogs.defaultChecked
                    )
                )
            }
        }

        let diagRoot = "\(logsRoot)/DiagnosticReports"
        if let diagChildren = listDirectChildren(of: diagRoot) {
            for childURL in diagChildren {
                if Task.isCancelled { break }
                let path = childURL.path
                let name = childURL.lastPathComponent
                if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) {
                    continue
                }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }
                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                guard size > 0 else { continue }
                let modDate = SafeFileOps.modificationDate(at: childURL)
                items.append(
                    CleanupItem(
                        categoryID: .userLogs,
                        displayName: "DiagnosticReports/\(name)",
                        path: path,
                        sizeBytes: size,
                        modifiedDate: modDate,
                        action: .permanentDelete,
                        isSelected: CleanupCategoryID.userLogs.defaultChecked
                    )
                )
            }
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .userLogs, items: items)
    }

    // MARK: - Temporary Caches

    private static func scanTemporaryCaches(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        guard let darwinCacheRoot = env.darwinUserCacheDirectory,
              let children = listDirectChildren(of: darwinCacheRoot) else {
            return CleanupCategoryResult(id: .temporaryCaches, items: [])
        }

        let rootsWithTemp = allowedRoots + [darwinCacheRoot]
        let cutoff = env.now.addingTimeInterval(-3.0 * 86_400)
        var items: [CleanupItem] = []

        for childURL in children {
            if Task.isCancelled { break }
            let path = childURL.path
            let name = childURL.lastPathComponent

            if name == AppConstants.bundleIdentifier {
                continue
            }
            if isExcluded(path: path, bundleID: name, exclusions: env.settings.exclusions) {
                continue
            }
            guard !isSymbolicLink(atPath: path),
                  (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: rootsWithTemp))) != nil else {
                continue
            }

            let modDate = SafeFileOps.modificationDate(at: childURL)
            guard let modDate, modDate < cutoff else { continue }

            let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
            guard size > 0 else { continue }

            items.append(
                CleanupItem(
                    categoryID: .temporaryCaches,
                    displayName: name,
                    path: path,
                    sizeBytes: size,
                    modifiedDate: modDate,
                    action: isDirectory(atPath: path) ? .permanentDeleteContents : .permanentDelete,
                    isSelected: CleanupCategoryID.temporaryCaches.defaultChecked
                )
            )
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .temporaryCaches, items: items)
    }

    // MARK: - Xcode Junk & Archives

    private static func scanXcodeJunk(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        var items: [CleanupItem] = []

        // 1. DerivedData
        let derivedDataRoot = "\(env.homeDirectory)/Library/Developer/Xcode/DerivedData"
        if let children = listDirectChildren(of: derivedDataRoot) {
            for childURL in children {
                if Task.isCancelled { break }
                let path = childURL.path
                if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }
                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                guard size > 0 else { continue }
                items.append(
                    CleanupItem(
                        categoryID: .xcodeJunk,
                        displayName: "DerivedData/\(childURL.lastPathComponent)",
                        path: path,
                        sizeBytes: size,
                        modifiedDate: SafeFileOps.modificationDate(at: childURL),
                        action: .permanentDelete,
                        isSelected: CleanupCategoryID.xcodeJunk.defaultChecked
                    )
                )
            }
        }

        // 2. iOS DeviceSupport (all but the newest per platform)
        let deviceSupportRoot = "\(env.homeDirectory)/Library/Developer/Xcode/iOS DeviceSupport"
        if let children = listDirectChildren(of: deviceSupportRoot) {
            let validDirs = children.filter { url in
                !isSymbolicLink(atPath: url.path) && isDirectory(atPath: url.path)
            }
            if validDirs.count > 1 {
                let sortedNewestFirst = validDirs.sorted { lhs, rhs in
                    compareDeviceSupportNewerFirst(lhs: lhs, rhs: rhs)
                }
                for olderURL in sortedNewestFirst.dropFirst() {
                    if Task.isCancelled { break }
                    let path = olderURL.path
                    if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
                    guard (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                        continue
                    }
                    let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                    guard size > 0 else { continue }
                    items.append(
                        CleanupItem(
                            categoryID: .xcodeJunk,
                            displayName: "iOS DeviceSupport/\(olderURL.lastPathComponent)",
                            path: path,
                            sizeBytes: size,
                            modifiedDate: SafeFileOps.modificationDate(at: olderURL),
                            action: .permanentDelete,
                            isSelected: CleanupCategoryID.xcodeJunk.defaultChecked
                        )
                    )
                }
            }
        }

        // 3. CoreSimulator Caches
        let simCachesRoot = "\(env.homeDirectory)/Library/Developer/CoreSimulator/Caches"
        if let children = listDirectChildren(of: simCachesRoot) {
            for childURL in children {
                if Task.isCancelled { break }
                let path = childURL.path
                if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }
                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                guard size > 0 else { continue }
                items.append(
                    CleanupItem(
                        categoryID: .xcodeJunk,
                        displayName: "CoreSimulator/\(childURL.lastPathComponent)",
                        path: path,
                        sizeBytes: size,
                        modifiedDate: SafeFileOps.modificationDate(at: childURL),
                        action: isDirectory(atPath: path) ? .permanentDeleteContents : .permanentDelete,
                        isSelected: CleanupCategoryID.xcodeJunk.defaultChecked
                    )
                )
            }
        }

        // 4. Unavailable simulators via xcrun simctl
        if !Task.isCancelled {
            let unavailable = env.simctlProvider.findUnavailableSimulators(homeDirectory: env.homeDirectory)
            if unavailable.count > 0 {
                items.append(
                    CleanupItem(
                        id: "xcode:simctl:unavailable",
                        categoryID: .xcodeJunk,
                        displayName: "Unavailable Simulators (\(unavailable.count))",
                        path: "\(env.homeDirectory)/Library/Developer/CoreSimulator/Devices",
                        sizeBytes: unavailable.estimatedBytes,
                        modifiedDate: nil,
                        action: .simctlDeleteUnavailable,
                        isSelected: CleanupCategoryID.xcodeJunk.defaultChecked
                    )
                )
            }
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .xcodeJunk, items: items)
    }

    private static func scanXcodeArchives(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        let archivesRoot = "\(env.homeDirectory)/Library/Developer/Xcode/Archives"
        guard let children = listDirectChildren(of: archivesRoot) else {
            return CleanupCategoryResult(id: .xcodeArchives, items: [])
        }
        var items: [CleanupItem] = []
        for childURL in children {
            if Task.isCancelled { break }
            let path = childURL.path
            if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
            guard !isSymbolicLink(atPath: path),
                  (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                continue
            }
            let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
            guard size > 0 else { continue }
            items.append(
                CleanupItem(
                    categoryID: .xcodeArchives,
                    displayName: childURL.lastPathComponent,
                    path: path,
                    sizeBytes: size,
                    modifiedDate: SafeFileOps.modificationDate(at: childURL),
                    action: .permanentDelete,
                    isSelected: CleanupCategoryID.xcodeArchives.defaultChecked
                )
            )
        }
        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .xcodeArchives, items: items)
    }

    // MARK: - Developer Caches

    private static func scanDeveloperCaches(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        var candidates: [(label: String, path: String)] = [
            ("npm Cache", "\(env.homeDirectory)/.npm/_cacache"),
            ("pnpm Store", "\(env.homeDirectory)/Library/pnpm/store"),
            ("pnpm Store (~/.pnpm-store)", "\(env.homeDirectory)/.pnpm-store"),
            ("pnpm Cache", "\(env.homeDirectory)/Library/Caches/pnpm"),
            ("Yarn Cache", "\(env.homeDirectory)/Library/Caches/Yarn"),
            ("Yarn Cache (~/.yarn)", "\(env.homeDirectory)/.yarn/cache"),
            ("Gradle Caches", "\(env.homeDirectory)/.gradle/caches"),
            ("CocoaPods Cache", "\(env.homeDirectory)/Library/Caches/CocoaPods"),
            ("pip Cache", "\(env.homeDirectory)/Library/Caches/pip"),
            ("Homebrew Cache", "\(env.homeDirectory)/Library/Caches/Homebrew"),
            ("Go Build Cache", "\(env.homeDirectory)/Library/Caches/go-build")
        ]

        var extraAllowedRoots = allowedRoots
        if let goCache = env.environmentVariables["GOCACHE"], !goCache.isEmpty {
            let cleanGoCache = PathPolicy.cleanLexicalPath(goCache)
            if policy.isPath(cleanGoCache, withinAnyOf: [env.homeDirectory], allowExactMatch: false),
               !candidates.contains(where: { $0.path == cleanGoCache }) {
                candidates.append(("Go Build Cache (GOCACHE)", cleanGoCache))
                extraAllowedRoots.append(cleanGoCache)
            }
        }

        var items: [CleanupItem] = []
        for candidate in candidates {
            if Task.isCancelled { break }
            let path = candidate.path
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            guard (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
            guard (try? policy.validate(path: path, context: .directoryContents(allowedRoots: extraAllowedRoots))) != nil else {
                continue
            }

            let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
            guard size > 0 else { continue }

            items.append(
                CleanupItem(
                    categoryID: .developerCaches,
                    displayName: candidate.label,
                    path: path,
                    sizeBytes: size,
                    modifiedDate: SafeFileOps.modificationDate(at: URL(filePath: path)),
                    action: .permanentDeleteContents,
                    isSelected: CleanupCategoryID.developerCaches.defaultChecked
                )
            )
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .developerCaches, items: items)
    }

    // MARK: - Mail Downloads

    private static func scanMailDownloads(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        let mailDownloadsRoot = "\(env.homeDirectory)/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"
        var st = stat()
        if lstat(mailDownloadsRoot, &st) != 0 {
            let err = errno
            if err == EPERM || err == EACCES {
                return CleanupCategoryResult(
                    id: .mailDownloads,
                    accessState: .requiresFullDiskAccess(reason: "Full Disk Access required to inspect Mail Downloads."),
                    items: []
                )
            }
            return CleanupCategoryResult(id: .mailDownloads, items: [])
        }

        guard let dirStream = opendir(mailDownloadsRoot) else {
            let err = errno
            if err == EPERM || err == EACCES {
                return CleanupCategoryResult(
                    id: .mailDownloads,
                    accessState: .requiresFullDiskAccess(reason: "Full Disk Access required to inspect Mail Downloads."),
                    items: []
                )
            }
            return CleanupCategoryResult(id: .mailDownloads, items: [])
        }
        closedir(dirStream)

        guard let children = listDirectChildren(of: mailDownloadsRoot) else {
            return CleanupCategoryResult(id: .mailDownloads, items: [])
        }

        var items: [CleanupItem] = []
        for childURL in children {
            if Task.isCancelled { break }
            let path = childURL.path
            if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
            guard !isSymbolicLink(atPath: path),
                  (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                continue
            }
            let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
            guard size > 0 else { continue }
            items.append(
                CleanupItem(
                    categoryID: .mailDownloads,
                    displayName: childURL.lastPathComponent,
                    path: path,
                    sizeBytes: size,
                    modifiedDate: SafeFileOps.modificationDate(at: childURL),
                    action: .permanentDelete,
                    isSelected: CleanupCategoryID.mailDownloads.defaultChecked
                )
            )
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .mailDownloads, items: items)
    }

    // MARK: - Old Installers

    private static func scanOldInstallers(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        let downloadsRoot = "\(env.homeDirectory)/Downloads"
        guard let children = listDirectChildren(of: downloadsRoot) else {
            return CleanupCategoryResult(id: .oldInstallers, items: [])
        }

        let cutoff = env.now.addingTimeInterval(-Double(env.settings.oldInstallerAgeThresholdDays) * 86_400)
        var items: [CleanupItem] = []

        for childURL in children {
            if Task.isCancelled { break }
            let path = childURL.path
            let ext = childURL.pathExtension.lowercased()
            guard ext == "dmg" || ext == "pkg" || ext == "mpkg" || ext == "zip" else { continue }

            if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
            guard !isSymbolicLink(atPath: path),
                  (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                continue
            }

            let modDate = SafeFileOps.modificationDate(at: childURL)
            guard let modDate, modDate < cutoff else { continue }

            if ext == "zip" {
                guard !isDirectory(atPath: path), env.zipInstallerInspector(path) else {
                    continue
                }
            }

            let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
            guard size > 0 else { continue }

            items.append(
                CleanupItem(
                    categoryID: .oldInstallers,
                    displayName: childURL.lastPathComponent,
                    path: path,
                    sizeBytes: size,
                    modifiedDate: modDate,
                    action: .permanentDelete,
                    isSelected: CleanupCategoryID.oldInstallers.defaultChecked
                )
            )
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .oldInstallers, items: items)
    }

    // MARK: - Trash

    private static func scanTrash(
        env: CleanupEnvironment,
        policy: PathPolicy,
        allowedRoots: [String]
    ) -> CleanupCategoryResult {
        var trashDirs = ["\(env.homeDirectory)/.Trash"]

        if env.scanMountedVolumeTrashes,
           let volumeURLs = FileManager.default.mountedVolumeURLs(
               includingResourceValuesForKeys: [.volumeIsReadOnlyKey],
               options: [.skipHiddenVolumes]
           ) {
            for volumeURL in volumeURLs {
                let volPath = PathPolicy.cleanLexicalPath(volumeURL.path)
                guard volPath != "/" else { continue }
                let isReadOnly = (try? volumeURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
                guard !isReadOnly else { continue }
                let volumeTrash = "\(volPath)/.Trashes/\(env.uid)"
                var st = stat()
                if lstat(volumeTrash, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                    trashDirs.append(volumeTrash)
                }
            }
        }

        var items: [CleanupItem] = []
        for trashDir in trashDirs {
            guard let children = listDirectChildren(of: trashDir) else { continue }
            for childURL in children {
                if Task.isCancelled { break }
                let path = childURL.path
                if childURL.lastPathComponent == ".DS_Store" { continue }
                if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }
                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                items.append(
                    CleanupItem(
                        categoryID: .trash,
                        displayName: childURL.lastPathComponent,
                        path: path,
                        sizeBytes: size,
                        modifiedDate: SafeFileOps.modificationDate(at: childURL),
                        action: .emptyTrash,
                        isSelected: CleanupCategoryID.trash.defaultChecked
                    )
                )
            }
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .trash, items: items)
    }

    // MARK: - System Caches & Logs (via Privileged Helper)

    private static func systemAllowedRoots(for env: CleanupEnvironment) -> [String] {
        [
            "\(env.systemLibraryDirectory)/Caches",
            "\(env.systemLibraryDirectory)/Logs",
            env.privateVarLogDirectory
        ]
    }

    private static func systemLockedResultIfNeeded(
        categoryID: CleanupCategoryID,
        env: CleanupEnvironment
    ) -> CleanupCategoryResult? {
        switch env.helperStatus {
        case .installed:
            return nil
        case .requiresApproval:
            return CleanupCategoryResult(
                id: categoryID,
                accessState: .helperNeedsApproval(reason: "Approve system helper in Settings → Login Items."),
                items: []
            )
        case .notInstalled:
            return CleanupCategoryResult(
                id: categoryID,
                accessState: .requiresPrivilegedHelper(reason: "Install the system helper to clean system-level items."),
                items: []
            )
        case .unavailableNoSigningIdentity:
            return CleanupCategoryResult(
                id: categoryID,
                accessState: .unavailableNoSigningIdentity(reason: "Locked: requires Apple Developer signing identity."),
                items: []
            )
        }
    }

    private static func scanSystemCaches(
        env: CleanupEnvironment,
        policy: PathPolicy
    ) -> CleanupCategoryResult {
        if let locked = systemLockedResultIfNeeded(categoryID: .systemCaches, env: env) {
            return locked
        }

        let sysCachesRoot = "\(env.systemLibraryDirectory)/Caches"
        let allowedRoots = systemAllowedRoots(for: env)
        guard let children = listDirectChildren(of: sysCachesRoot) else {
            return CleanupCategoryResult(id: .systemCaches, items: [])
        }

        var items: [CleanupItem] = []
        for childURL in children {
            if Task.isCancelled { break }
            let path = childURL.path
            let name = childURL.lastPathComponent
            if isExcluded(path: path, bundleID: name, exclusions: env.settings.exclusions) {
                continue
            }
            guard !isSymbolicLink(atPath: path),
                  (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                continue
            }

            let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
            guard size > 0 else { continue }
            items.append(
                CleanupItem(
                    categoryID: .systemCaches,
                    displayName: name,
                    path: path,
                    sizeBytes: size,
                    modifiedDate: SafeFileOps.modificationDate(at: childURL),
                    action: isDirectory(atPath: path) ? .permanentDeleteContents : .permanentDelete,
                    bundleIdentifier: name,
                    isSelected: CleanupCategoryID.systemCaches.defaultChecked
                )
            )
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .systemCaches, items: items)
    }

    private static func scanSystemLogs(
        env: CleanupEnvironment,
        policy: PathPolicy
    ) -> CleanupCategoryResult {
        if let locked = systemLockedResultIfNeeded(categoryID: .systemLogs, env: env) {
            return locked
        }

        let sysLogsRoot = "\(env.systemLibraryDirectory)/Logs"
        let allowedRoots = systemAllowedRoots(for: env)
        let cutoff = env.now.addingTimeInterval(-Double(env.settings.logAgeThresholdDays) * 86_400)
        var items: [CleanupItem] = []

        // 1. /Library/Logs/* older than threshold (excluding DiagnosticReports)
        if let children = listDirectChildren(of: sysLogsRoot) {
            for childURL in children {
                if Task.isCancelled { break }
                let path = childURL.path
                let name = childURL.lastPathComponent
                if name == "DiagnosticReports" { continue }
                if isExcluded(path: path, bundleID: name, exclusions: env.settings.exclusions) { continue }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }
                guard let modDate = SafeFileOps.modificationDate(at: childURL), modDate < cutoff else { continue }
                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                guard size > 0 else { continue }
                items.append(
                    CleanupItem(
                        categoryID: .systemLogs,
                        displayName: name,
                        path: path,
                        sizeBytes: size,
                        modifiedDate: modDate,
                        action: .permanentDelete,
                        isSelected: CleanupCategoryID.systemLogs.defaultChecked
                    )
                )
            }
        }

        // 2. /Library/Logs/DiagnosticReports/*
        if let diagChildren = listDirectChildren(of: "\(sysLogsRoot)/DiagnosticReports") {
            for childURL in diagChildren {
                if Task.isCancelled { break }
                let path = childURL.path
                if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }
                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                guard size > 0 else { continue }
                items.append(
                    CleanupItem(
                        categoryID: .systemLogs,
                        displayName: "DiagnosticReports/\(childURL.lastPathComponent)",
                        path: path,
                        sizeBytes: size,
                        modifiedDate: SafeFileOps.modificationDate(at: childURL),
                        action: .permanentDelete,
                        isSelected: CleanupCategoryID.systemLogs.defaultChecked
                    )
                )
            }
        }

        // 3. Rotated logs /private/var/log/*.gz and *.bz2
        if let varLogChildren = listDirectChildren(of: env.privateVarLogDirectory) {
            for childURL in varLogChildren {
                if Task.isCancelled { break }
                let path = childURL.path
                let ext = childURL.pathExtension.lowercased()
                guard ext == "gz" || ext == "bz2" else { continue }
                if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }
                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                guard size > 0 else { continue }
                items.append(
                    CleanupItem(
                        categoryID: .systemLogs,
                        displayName: childURL.lastPathComponent,
                        path: path,
                        sizeBytes: size,
                        modifiedDate: SafeFileOps.modificationDate(at: childURL),
                        action: .permanentDelete,
                        isSelected: CleanupCategoryID.systemLogs.defaultChecked
                    )
                )
            }
        }

        // 4. /private/var/log/asl/*.asl
        if let aslChildren = listDirectChildren(of: "\(env.privateVarLogDirectory)/asl") {
            for childURL in aslChildren {
                if Task.isCancelled { break }
                let path = childURL.path
                guard childURL.pathExtension.lowercased() == "asl" else { continue }
                if isExcluded(path: path, bundleID: nil, exclusions: env.settings.exclusions) { continue }
                guard !isSymbolicLink(atPath: path),
                      (try? policy.validate(path: path, context: .cleanupOrLeftover(allowedRoots: allowedRoots))) != nil else {
                    continue
                }
                let size = (try? SafeFileOps.allocatedSize(atPath: path)) ?? 0
                guard size > 0 else { continue }
                items.append(
                    CleanupItem(
                        categoryID: .systemLogs,
                        displayName: "asl/\(childURL.lastPathComponent)",
                        path: path,
                        sizeBytes: size,
                        modifiedDate: SafeFileOps.modificationDate(at: childURL),
                        action: .permanentDelete,
                        isSelected: CleanupCategoryID.systemLogs.defaultChecked
                    )
                )
            }
        }

        items.sort { $0.sizeBytes > $1.sizeBytes }
        return CleanupCategoryResult(id: .systemLogs, items: items)
    }

    // MARK: - Helpers

    public static func defaultZipContainsInstaller(atPath path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/unzip")
        process.arguments = ["-Z1", path]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()

        do {
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8) else {
                return false
            }
            for line in text.split(separator: "\n") {
                let lower = line.lowercased()
                if lower.contains(".app/") || lower.hasSuffix(".pkg") || lower.hasSuffix(".mpkg") || lower.contains(".pkg/") {
                    return true
                }
            }
            return false
        } catch {
            return false
        }
    }

    private static func listDirectChildren(of dirPath: String) -> [URL]? {
        let url = URL(filePath: dirPath, directoryHint: .isDirectory)
        return try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: Array(SafeFileOps.sizeResourceKeys),
            options: []
        )
    }

    private static func isSymbolicLink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func isDirectory(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isExcluded(path: String, bundleID: String?, exclusions: [ExclusionEntry]) -> Bool {
        let clean = PathPolicy.cleanLexicalPath(path)
        for entry in exclusions {
            switch entry.kind {
            case .path:
                let excluded = PathPolicy.cleanLexicalPath(entry.value)
                if clean == excluded || clean.hasPrefix(excluded + "/") {
                    return true
                }
            case .bundleID:
                let targetID = entry.value.lowercased()
                if let bundleID, bundleID.lowercased() == targetID {
                    return true
                }
                let filename = (clean as NSString).lastPathComponent.lowercased()
                if filename == targetID || filename.hasPrefix(targetID + ".") {
                    return true
                }
            }
        }
        return false
    }

    private static func compareDeviceSupportNewerFirst(lhs: URL, rhs: URL) -> Bool {
        let lhsVersion = parseOSVersionComponents(lhs.lastPathComponent)
        let rhsVersion = parseOSVersionComponents(rhs.lastPathComponent)
        if lhsVersion != rhsVersion {
            let maxCount = max(lhsVersion.count, rhsVersion.count)
            for i in 0..<maxCount {
                let l = i < lhsVersion.count ? lhsVersion[i] : 0
                let r = i < rhsVersion.count ? rhsVersion[i] : 0
                if l != r { return l > r }
            }
        }
        let lDate = SafeFileOps.modificationDate(at: lhs) ?? .distantPast
        let rDate = SafeFileOps.modificationDate(at: rhs) ?? .distantPast
        return lDate > rDate
    }

    private static func parseOSVersionComponents(_ name: String) -> [Int] {
        // Matches version tokens like "17.5.1" inside "17.5.1 (21F90)" or "iPhone15,2 18.0 (22A335)".
        let tokens = name.split(separator: " ")
        for token in tokens {
            let s = String(token)
            if s.contains(".") && s.allSatisfy({ $0.isNumber || $0 == "." }) {
                return s.split(separator: ".").compactMap { Int($0) }
            }
        }
        return []
    }
}
