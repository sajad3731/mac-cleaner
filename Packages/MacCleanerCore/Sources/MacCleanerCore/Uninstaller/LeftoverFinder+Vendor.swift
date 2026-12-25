import Foundation
import MacCleanerShared
import Security

/// Finds files a vendor installs under names that differ from the app's bundle ID or name,
/// such as Logi Options+ (`com.logi.optionsplus`) putting its agent in
/// `/Library/Application Support/Logitech.localized/LogiOptionsPlus` and data in
/// `/Library/Application Support/Logi`, `/Users/Shared/logi` and `/Applications/Utilities`.
///
/// Evidence, strongest first:
/// 1. launchd jobs of the app (plist name or `Label` matches the bundle ID): the folder holding
///    their `Program` is the app's own (High).
/// 2. Vendor folders (name starts with the bundle ID's vendor token, `logi`), only when they are
///    named exactly like the token, hold a launchd program of the app, or hold a child named like
///    the app. Children named like the app are High, the rest Low.
/// 3. Bundles in the Applications folders from the same team (or vendor bundle-ID prefix when
///    unsigned): non-app bundles named like the app are High; other apps are always Low.
/// 4. Any other launchd job whose `Program` lives inside an item found above.
extension LeftoverFinder {
    static let genericVendorTokens: Set<String> = [
        "apple", "github", "gitlab", "googlecode", "sourceforge", "example", "company",
        "electron", "electronjs", "app", "apps", "mac", "macos", "osx", "local", "test"
    ]

    /// Lowercased, alphanumerics only, `.localized` / `.app` / `.bundle` dropped, `+` spelled "plus".
    public static func normalizedName(_ name: String) -> String {
        var value = name.lowercased()
        for suffix in [".localized", ".app", ".bundle"] where value.hasSuffix(suffix) {
            value.removeLast(suffix.count)
        }
        value = value.replacingOccurrences(of: "+", with: "plus")
        return String(String.UnicodeScalarView(value.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    /// Second reverse-DNS component of the bundle ID (`com.logi.optionsplus` gives `logi`).
    public static func vendorToken(bundleID: String?) -> String? {
        guard let parts = bundleID?.lowercased().split(separator: "."), parts.count >= 3 else { return nil }
        let token = normalizedName(String(parts[1]))
        guard token.count >= 4, !genericVendorTokens.contains(token) else { return nil }
        return token
    }

    /// `com.logi.` for `com.logi.optionsplus`.
    static func vendorBundlePrefix(bundleID: String?) -> String? {
        guard let parts = bundleID?.lowercased().split(separator: "."), parts.count >= 3 else { return nil }
        return "\(parts[0]).\(parts[1])."
    }

    /// Normalized names the app goes by: display name, bundle file name, last bundle ID component.
    static func nameKeys(for app: InstalledApp) -> Set<String> {
        var names = [app.name, app.bundleFilename]
        if let last = app.bundleIdentifier?.split(separator: ".").last {
            names.append(String(last))
        }
        return Set(names.map(normalizedName).filter { $0.count >= 4 })
    }

    /// Bundle ID and team of a bundle. A plain wrapper folder (`Driver Installer.bundle` holding
    /// a signed `Driver Installer.app`) reports its first nested app instead.
    static func bundleSigningInfo(at url: URL) -> (bundleID: String?, teamID: String?) {
        let own = ownSigningInfo(at: url)
        guard own.bundleID == nil, own.teamID == nil,
              let nestedApp = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
                .sorted()
                .first(where: { $0.lowercased().hasSuffix(".app") }) else {
            return own
        }
        return ownSigningInfo(at: url.appendingPathComponent(nestedApp))
    }

    private static func ownSigningInfo(at url: URL) -> (bundleID: String?, teamID: String?) {
        let bundleID = Bundle(url: url)?.bundleIdentifier
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else {
            return (bundleID, nil)
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty else {
            return (bundleID, nil)
        }
        return (bundleID, team)
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func appendRelatedVendorItems(
        for app: InstalledApp,
        allInstalledApps: [InstalledApp],
        policy: PathPolicy,
        allowedUserRoots: [String],
        allowedSystemRoots: [String],
        items: inout [LeftoverItem],
        seenIDs: inout Set<String>
    ) {
        let userLib = "\(homeDirectory)/Library"
        let systemSupport = "\(systemLibraryDirectory)/Application Support"
        let userSupport = "\(userLib)/Application Support"
        let appBundlePath = PathPolicy.cleanLexicalPath(app.bundleURL.path)
        let keys = Self.nameKeys(for: app)
        let token = Self.vendorToken(bundleID: app.bundleIdentifier)
        let bundlePrefix = Self.vendorBundlePrefix(bundleID: app.bundleIdentifier)
        let appTeam = app.teamIdentifier ?? app.entitlementTeamIdentifier
        let bundleRoots = applicationDirectories + allowedUserRoots + allowedSystemRoots

        // APFS is case-insensitive by default: `~/Library/Application Support/logioptionsplus`
        // and `.../LogiOptionsPlus` are the same folder.
        var seenPaths = Set(items.map { $0.path.lowercased() })

        func isInside(_ path: String, _ root: String) -> Bool {
            let lowerPath = path.lowercased()
            let lowerRoot = root.lowercased()
            return lowerPath == lowerRoot || lowerPath.hasPrefix(lowerRoot + "/")
        }

        func add(_ item: LeftoverItem?) {
            guard let item, !seenPaths.contains(item.path.lowercased()) else { return }
            guard seenIDs.insert(item.id).inserted else { return }
            seenPaths.insert(item.path.lowercased())
            items.append(item)
        }

        func supportItem(_ path: String, _ confidence: LeftoverConfidence) -> LeftoverItem? {
            let isHigh = confidence == .high
            if isInside(path, systemSupport) {
                return makeFileLeftover(
                    appID: app.id,
                    category: isHigh ? .applicationSupport : .relatedVendorItems,
                    kind: isHigh ? .systemApplicationSupport : .vendorData,
                    confidence: confidence,
                    requiresHelper: true,
                    path: path,
                    policy: policy,
                    allowedRoots: allowedSystemRoots
                )
            }
            if sharedDirectories.contains(where: { isInside(path, $0) }) {
                return makeFileLeftover(
                    appID: app.id,
                    category: .relatedVendorItems,
                    kind: .vendorData,
                    confidence: confidence,
                    requiresHelper: false,
                    path: path,
                    policy: policy,
                    allowedRoots: sharedDirectories
                )
            }
            if isInside(path, userLib) {
                return makeFileLeftover(
                    appID: app.id,
                    category: isHigh ? .applicationSupport : .relatedVendorItems,
                    kind: isHigh ? .userApplicationSupport : .vendorData,
                    confidence: confidence,
                    requiresHelper: false,
                    path: path,
                    policy: policy,
                    allowedRoots: allowedUserRoots
                )
            }
            return nil
        }

        func bundleItem(_ path: String, _ confidence: LeftoverConfidence) -> LeftoverItem? {
            let isApp = path.lowercased().hasSuffix(".app")
            return makeFileLeftover(
                appID: app.id,
                category: .relatedVendorItems,
                kind: .companionBundle,
                confidence: confidence,
                requiresHelper: false,
                path: path,
                policy: policy,
                allowedRoots: bundleRoots,
                context: isApp ? .applicationBundle(allowedRoots: bundleRoots) : nil
            )
        }

        func isBundleName(_ name: String) -> Bool {
            ["app", "bundle", "framework", "plugin", "prefpane", "kext"].contains((name as NSString).pathExtension.lowercased())
        }

        /// The folder a launchd program belongs to: `<Support>/<Vendor>/<Product>`, or
        /// `<Support>/<Product>` when the product holds the binary or bundle directly,
        /// or the outermost bundle when it lives in an Applications folder.
        func programRoot(_ program: String) -> (path: String, vendorDirectory: String?)? {
            if isInside(program, appBundlePath) { return nil }
            for supportRoot in [systemSupport, userSupport] where isInside(program, supportRoot) && program.count > supportRoot.count {
                let components = program.dropFirst(supportRoot.count + 1).split(separator: "/").map(String.init)
                guard components.count >= 2 else { return nil }
                let top = "\(supportRoot)/\(components[0])"
                if components.count == 2 || isBundleName(components[1]) {
                    return (top, nil)
                }
                return ("\(top)/\(components[1])", top)
            }
            for directory in applicationDirectories where isInside(program, directory) && program.count > directory.count {
                var current = directory
                for component in program.dropFirst(directory.count + 1).split(separator: "/") {
                    current += "/\(component)"
                    let ext = (String(component) as NSString).pathExtension.lowercased()
                    if ext == "app" || ext == "bundle" {
                        return (current, nil)
                    }
                }
                return nil
            }
            return nil
        }

        // 1. launchd jobs, and the folders their programs run from.
        let launchDirectories: [(directory: String, kind: LeftoverKind, isSystem: Bool, roots: [String])] = [
            ("\(userLib)/LaunchAgents", .userLaunchAgent, false, allowedUserRoots),
            ("\(systemLibraryDirectory)/LaunchAgents", .systemLaunchAgent, true, allowedSystemRoots),
            ("\(systemLibraryDirectory)/LaunchDaemons", .systemLaunchDaemon, true, allowedSystemRoots)
        ]
        var jobs: [(job: LaunchdJob, kind: LeftoverKind, isSystem: Bool, roots: [String])] = []
        for entry in launchDirectories {
            for child in listDirectChildren(of: entry.directory) where child.pathExtension == "plist" {
                let path = PathPolicy.cleanLexicalPath(child.path)
                guard !isSymbolicLink(atPath: path), let job = LaunchdJob.read(plistPath: path) else { continue }
                jobs.append((job, entry.kind, entry.isSystem, entry.roots))
            }
        }

        func launchItem(_ entry: (job: LaunchdJob, kind: LeftoverKind, isSystem: Bool, roots: [String]), _ confidence: LeftoverConfidence) -> LeftoverItem? {
            makeFileLeftover(
                appID: app.id,
                category: .launchItems,
                kind: entry.kind,
                confidence: confidence,
                requiresHelper: entry.isSystem,
                path: entry.job.plistPath,
                policy: policy,
                allowedRoots: entry.roots
            )
        }

        var vendorEvidence = Set<String>()
        if let bundleID = app.bundleIdentifier, !bundleID.isEmpty {
            let siblingIDs = Self.moreSpecificBundleIDs(than: bundleID, in: allInstalledApps.filter { $0.bundleURL != app.bundleURL })
            for entry in jobs {
                let alreadyFound = seenPaths.contains(entry.job.plistPath.lowercased())
                let labelMatches = entry.job.label.map { label in
                    matchesFullIdentifierToken(label, identifier: bundleID)
                        && !siblingIDs.contains { matchesFullIdentifierToken(label.lowercased(), identifier: $0) }
                } ?? false
                guard alreadyFound || labelMatches else { continue }
                if !alreadyFound {
                    add(launchItem(entry, .high))
                }
                guard let program = entry.job.programPath, let root = programRoot(program) else { continue }
                if let vendorDirectory = root.vendorDirectory {
                    vendorEvidence.insert(vendorDirectory.lowercased())
                }
                let name = (root.path as NSString).lastPathComponent
                let ext = (name as NSString).pathExtension.lowercased()
                add((ext == "app" || ext == "bundle") ? bundleItem(root.path, .high) : supportItem(root.path, .high))
            }
        }

        // 2. Vendor folders in Application Support, Caches, Logs and /Users/Shared.
        if let token {
            let containerRoots = [systemSupport, userSupport, "\(userLib)/Caches", "\(userLib)/Logs"] + sharedDirectories
            for root in containerRoots {
                for child in listDirectChildren(of: root) {
                    let path = PathPolicy.cleanLexicalPath(child.path)
                    guard !seenPaths.contains(path.lowercased()), !isSymbolicLink(atPath: path) else { continue }
                    let normalized = Self.normalizedName(child.lastPathComponent)
                    guard normalized.hasPrefix(token) else { continue }
                    if keys.contains(normalized) {
                        add(supportItem(path, .low))
                        continue
                    }

                    var isDirectory: ObjCBool = false
                    FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                    let children = isDirectory.boolValue ? listDirectChildren(of: path) : []
                    let namedLikeApp = children.contains { keys.contains(Self.normalizedName($0.lastPathComponent)) }
                    let holdsAppProgram = vendorEvidence.contains(path.lowercased())
                    // A removed app's name is often a guess: a whole vendor folder (which may hold the
                    // vendor's other, still installed software) needs stronger evidence than its name.
                    guard (normalized == token && !app.isRemoved) || holdsAppProgram || namedLikeApp else { continue }

                    if isDirectory.boolValue && (holdsAppProgram || namedLikeApp) {
                        for grandchild in children {
                            let name = grandchild.lastPathComponent
                            guard name != ".DS_Store", name != ".localized" else { continue }
                            let grandchildPath = PathPolicy.cleanLexicalPath(grandchild.path)
                            let confidence: LeftoverConfidence = keys.contains(Self.normalizedName(name)) ? .high : .low
                            let ext = grandchild.pathExtension.lowercased()
                            add((ext == "app" || ext == "bundle")
                                ? bundleItem(grandchildPath, confidence)
                                : supportItem(grandchildPath, confidence))
                        }
                    } else if !app.isRemoved {
                        add(supportItem(path, .low))
                    }
                }
            }
        }

        // 3. Companion bundles in the Applications folders, proven by team ID (or vendor prefix when unsigned).
        // A removed app has no signature to prove a team with; other installed apps are never its leftovers.
        for directory in applicationDirectories where !app.isRemoved {
            for child in listDirectChildren(of: directory) {
                let ext = child.pathExtension.lowercased()
                guard ext == "app" || ext == "bundle" else { continue }
                let path = PathPolicy.cleanLexicalPath(child.path)
                guard path.lowercased() != appBundlePath.lowercased(),
                      child.resolvingSymlinksInPath().path != app.bundleURL.resolvingSymlinksInPath().path,
                      !seenPaths.contains(path.lowercased()),
                      !isSymbolicLink(atPath: path) else { continue }
                let normalized = Self.normalizedName(child.lastPathComponent)
                let namedLikeApp = keys.contains { normalized.hasPrefix($0) }
                let vendorNamed = token.map { normalized.hasPrefix($0) } ?? false
                guard namedLikeApp || vendorNamed else { continue }

                let info = Self.bundleSigningInfo(at: child)
                let sameTeam = appTeam != nil && info.teamID == appTeam
                let samePrefix = bundlePrefix.map { info.bundleID?.lowercased().hasPrefix($0) ?? false } ?? false
                let teamUnknown = appTeam == nil || info.teamID == nil
                guard sameTeam || (teamUnknown && samePrefix) else { continue }

                // Another .app may be something the user still runs: never pre-checked.
                let confidence: LeftoverConfidence = (namedLikeApp && ext != "app") ? .high : .low
                add(bundleItem(path, confidence))
            }
        }

        // 4. Remaining launchd jobs whose program lives in something found above.
        let highRoots = [appBundlePath] + items.filter { $0.confidence == .high && $0.kind != .packageReceipt }.map(\.path)
        let lowRoots = items.filter { $0.confidence == .low && $0.kind != .packageReceipt }.map(\.path)
        for entry in jobs where !seenPaths.contains(entry.job.plistPath.lowercased()) {
            guard let program = entry.job.programPath else { continue }
            if highRoots.contains(where: { isInside(program, $0) }) {
                add(launchItem(entry, .high))
            } else if !app.isRemoved, lowRoots.contains(where: { isInside(program, $0) }) {
                add(launchItem(entry, .low))
            }
        }
    }
}
