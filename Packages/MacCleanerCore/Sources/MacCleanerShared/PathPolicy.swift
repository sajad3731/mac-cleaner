import Darwin
import Foundation

public enum PathValidationError: Error, Equatable, Sendable, LocalizedError {
    case emptyPath
    case relativePath
    case containsTraversalComponent
    case containsNullByte
    case deniedPath(String)
    case outsideAllowedRoots
    case symlinkEscapesRoot
    case unresolvableParent
    case insideApplicationBundle

    public var errorDescription: String? {
        switch self {
        case .emptyPath:
            return "Path is empty."
        case .relativePath:
            return "Path must be absolute."
        case .containsTraversalComponent:
            return "Path contains parent directory traversal ('..')."
        case .containsNullByte:
            return "Path contains an invalid null byte."
        case .deniedPath(let detail):
            return "Path is protected by the safety deny list (\(detail))."
        case .outsideAllowedRoots:
            return "Path is outside the allowed category roots."
        case .symlinkEscapesRoot:
            return "Symlink resolves outside its allowed root."
        case .unresolvableParent:
            return "Unable to resolve path safely."
        case .insideApplicationBundle:
            return "Modifying files inside an application bundle is forbidden."
        }
    }
}

public enum PathValidationContext: Sendable {
    /// Standard cleanup item or leftover inside an allowlisted directory root.
    case cleanupOrLeftover(allowedRoots: [String])
    /// Deleting contents of an allowlisted directory (target must match or live within allowedRoots).
    case directoryContents(allowedRoots: [String])
    /// Whole .app bundle uninstall target (only allowed in /Applications or ~/Applications).
    case applicationBundle(allowedRoots: [String])
    /// Browser history, cookies, and recent-items files. Like `cleanupOrLeftover`, except that the
    /// exact Safari history database files are exempt from the `~/Library/Safari` deny entry.
    case privacyData(allowedRoots: [String])
}

/// Shared allowlist / denylist and anti-symlink/TOCTOU path validator enforced by both app and helper.
public struct PathPolicy: Sendable {
    public let homeDirectory: String

    public init(homeDirectory: String = NSHomeDirectory()) {
        self.homeDirectory = Self.cleanLexicalPath(homeDirectory)
    }

    public static let systemAllowedCleanupRoots: [String] = [
        "/Library/Caches",
        "/Library/Logs",
        "/private/var/log"
    ]

    public static let systemAllowedUninstallerRoots: [String] = [
        "/Library/LaunchAgents",
        "/Library/LaunchDaemons",
        "/Library/PrivilegedHelperTools",
        "/Library/Application Support"
    ]

    /// Machine-wide vendor data outside `/Library` (for example `/Users/Shared/<vendor>`).
    /// Only children are ever valid targets, never the root itself.
    public static let sharedVendorRoots: [String] = [
        "/Users/Shared"
    ]

    public var userAllowedCleanupRoots: [String] {
        var roots = [
            "\(homeDirectory)/Library/Caches",
            "\(homeDirectory)/Library/Logs",
            "\(homeDirectory)/Library/Developer/Xcode/DerivedData",
            "\(homeDirectory)/Library/Developer/Xcode/iOS DeviceSupport",
            "\(homeDirectory)/Library/Developer/Xcode/Archives",
            "\(homeDirectory)/Library/Developer/CoreSimulator/Caches",
            "\(homeDirectory)/.npm/_cacache",
            "\(homeDirectory)/.npm/_npx",
            "\(homeDirectory)/.bun/install/cache",
            "\(homeDirectory)/Library/pnpm/store",
            "\(homeDirectory)/.pnpm-store",
            "\(homeDirectory)/Library/Caches/pnpm",
            "\(homeDirectory)/Library/Caches/Yarn",
            "\(homeDirectory)/.yarn/cache",
            "\(homeDirectory)/.yarn/berry/cache",
            "\(homeDirectory)/.gradle/caches",
            "\(homeDirectory)/Library/Caches/CocoaPods",
            "\(homeDirectory)/Library/Caches/pip",
            "\(homeDirectory)/Library/Caches/Homebrew",
            "\(homeDirectory)/Library/Caches/go-build",
            "\(homeDirectory)/Library/Containers/com.apple.mail/Data/Library/Mail Downloads",
            "\(homeDirectory)/Downloads",
            "\(homeDirectory)/.Trash"
        ]
        roots.append(contentsOf: Self.volumeTrashRoots())
        if let darwinUserCache = Self.darwinUserCacheDirectory() {
            roots.append(darwinUserCache)
        }
        return roots.map(Self.cleanLexicalPath)
    }

    /// Per-volume Trash folders of the current user (`/Volumes/<volume>/.Trashes/<uid>`).
    /// Only these are allowed on external volumes, never the volumes themselves.
    /// Symlinked entries (such as the boot volume's alias in /Volumes) are skipped.
    public static func volumeTrashRoots(
        volumesDirectory: String = "/Volumes",
        uid: uid_t = getuid()
    ) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: volumesDirectory) else {
            return []
        }
        var roots: [String] = []
        for name in names where !name.hasPrefix(".") {
            let volume = "\(volumesDirectory)/\(name)"
            var st = stat()
            guard lstat(volume, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            roots.append(cleanLexicalPath("\(volume)/.Trashes/\(uid)"))
        }
        return roots
    }

    public var userAllowedUninstallerRoots: [String] {
        [
            "/Applications",
            "\(homeDirectory)/Applications",
            "\(homeDirectory)/Library/Application Support",
            "\(homeDirectory)/Library/Caches",
            "\(homeDirectory)/Library/HTTPStorages",
            "\(homeDirectory)/Library/WebKit",
            "\(homeDirectory)/Library/Cookies",
            "\(homeDirectory)/Library/Preferences",
            "\(homeDirectory)/Library/Saved Application State",
            "\(homeDirectory)/Library/Containers",
            "\(homeDirectory)/Library/Application Scripts",
            "\(homeDirectory)/Library/Group Containers",
            "\(homeDirectory)/Library/Logs",
            "\(homeDirectory)/Library/LaunchAgents"
        ].map(Self.cleanLexicalPath)
    }

    public static func darwinUserCacheDirectory() -> String? {
        let size = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        let written = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, size)
        guard written > 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { ptr -> String in
            let uint8Ptr = UnsafeRawPointer(ptr.baseAddress!).assumingMemoryBound(to: UInt8.self)
            return String(decoding: UnsafeBufferPointer(start: uint8Ptr, count: strnlen(ptr.baseAddress!, size)), as: UTF8.self)
        }
        return cleanLexicalPath(path)
    }

    /// Validates a path lexically, checks hardcoded deny list, checks allowed roots,
    /// and verifies symlink resolution does not escape allowed roots.
    @discardableResult
    public func validate(
        path rawPath: String,
        context: PathValidationContext
    ) throws -> String {
        guard !rawPath.isEmpty else {
            throw PathValidationError.emptyPath
        }
        guard !rawPath.utf8.contains(0) else {
            throw PathValidationError.containsNullByte
        }
        guard rawPath.hasPrefix("/") else {
            throw PathValidationError.relativePath
        }

        let rawComponents = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        if rawComponents.contains("..") || rawComponents.contains(".") {
            throw PathValidationError.containsTraversalComponent
        }

        let cleanPath = Self.cleanLexicalPath(rawPath)
        try checkHardcodedDenyList(cleanPath, context: context)

        let allowedRoots: [String]
        let allowExactRootMatch: Bool
        switch context {
        case .cleanupOrLeftover(let roots):
            allowedRoots = roots.map(Self.cleanLexicalPath)
            allowExactRootMatch = false
        case .directoryContents(let roots):
            allowedRoots = roots.map(Self.cleanLexicalPath)
            allowExactRootMatch = true
        case .applicationBundle(let roots):
            allowedRoots = roots.map(Self.cleanLexicalPath)
            allowExactRootMatch = false
        case .privacyData(let roots):
            allowedRoots = roots.map(Self.cleanLexicalPath)
            allowExactRootMatch = false
        }

        let resolvedRoots = allowedRoots.map { resolvePathForContainmentCheck($0) }

        let lexicallyAllowed = isPath(cleanPath, withinAnyOf: allowedRoots, allowExactMatch: allowExactRootMatch)
            || isPath(cleanPath, withinAnyOf: resolvedRoots, allowExactMatch: allowExactRootMatch)
        guard lexicallyAllowed else {
            throw PathValidationError.outsideAllowedRoots
        }

        let resolvedTarget = resolvePathForContainmentCheck(cleanPath)
        try checkHardcodedDenyList(resolvedTarget, context: context)

        guard isPath(resolvedTarget, withinAnyOf: resolvedRoots, allowExactMatch: allowExactRootMatch) else {
            throw PathValidationError.symlinkEscapesRoot
        }

        // If target itself is a symlink, verify what it points to does not escape.
        var statBuf = stat()
        if lstat(cleanPath, &statBuf) == 0, (statBuf.st_mode & S_IFMT) == S_IFLNK {
            if let destination = resolveRealPathIfPossible(cleanPath) {
                try checkHardcodedDenyList(destination, context: context)
                guard isPath(destination, withinAnyOf: resolvedRoots, allowExactMatch: allowExactRootMatch) else {
                    throw PathValidationError.symlinkEscapesRoot
                }
            } else if let linkDest = try? FileManager.default.destinationOfSymbolicLink(atPath: cleanPath) {
                // Dangling symlink: resolve symlink string relative to its resolved parent directory.
                let parent = (cleanPath as NSString).deletingLastPathComponent
                let resolvedParent = resolvePathForContainmentCheck(parent)
                let combined = linkDest.hasPrefix("/")
                    ? linkDest
                    : (resolvedParent as NSString).appendingPathComponent(linkDest)
                let normalizedDest = Self.lexicallyResolveRelativeSegments(combined)
                try checkHardcodedDenyList(normalizedDest, context: context)
                guard isPath(normalizedDest, withinAnyOf: resolvedRoots, allowExactMatch: allowExactRootMatch) else {
                    throw PathValidationError.symlinkEscapesRoot
                }
            } else {
                throw PathValidationError.unresolvableParent
            }
        }

        return cleanPath
    }

    public func isPath(_ path: String, withinAnyOf roots: [String], allowExactMatch: Bool) -> Bool {
        let clean = Self.cleanLexicalPath(path)
        for root in roots {
            let cleanRoot = Self.cleanLexicalPath(root)
            if clean == cleanRoot {
                if allowExactMatch {
                    return true
                }
                continue
            }
            let prefix = cleanRoot == "/" ? "/" : cleanRoot + "/"
            if clean.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    public func checkHardcodedDenyList(_ path: String, context: PathValidationContext) throws {
        let clean = Self.cleanLexicalPath(path)
        let resolvedHome = resolveRealPathIfPossible(homeDirectory) ?? homeDirectory

        let fixedDeniedPrefixes = [
            "/System",
            "/usr",
            "/bin",
            "/sbin",
            "/private/var/db",
            "/private/var/vm",
            "/var/db",
            "/var/vm",
            "/Volumes/.timemachine"
        ]
        for denied in fixedDeniedPrefixes where isPath(clean, withinAnyOf: [denied], allowExactMatch: true) {
            throw PathValidationError.deniedPath(denied)
        }

        // Running session temp dirs: /private/var/folders/*/*/T (or /var/folders/*/*/T)
        if isVarFoldersSessionTempPath(clean) {
            throw PathValidationError.deniedPath("/private/var/folders/*/*/T")
        }

        // Home-relative protected locations (checked against both lexical and resolved home).
        let homeRoots = Array(Set([homeDirectory, resolvedHome]))
        let homeDeniedSubpaths = [
            "Library/Keychains",
            "Library/Mobile Documents",
            "Library/CloudStorage",
            "Library/Mail",
            "Library/Messages",
            "Library/Photos",
            "Library/Safari"
        ]
        for home in homeRoots {
            if case .privacyData = context,
               Self.safariHistoryFileNames.contains(where: { clean == "\(home)/Library/Safari/\($0)" }) {
                continue
            }
            for subpath in homeDeniedSubpaths {
                let deniedPath = "\(home)/\(subpath)"
                if isPath(clean, withinAnyOf: [deniedPath], allowExactMatch: true) {
                    throw PathValidationError.deniedPath("~/\(subpath)")
                }
            }
        }

        // Component-based protections: .photoslibrary, Time Machine, and .app internals
        let components = (clean as NSString).pathComponents
        for (index, component) in components.enumerated() {
            let lower = component.lowercased()
            if lower.hasSuffix(".photoslibrary") {
                throw PathValidationError.deniedPath(".photoslibrary")
            }
            if component == ".MobileBackups" || component == "Backups.backupdb" || component == ".timemachine" {
                throw PathValidationError.deniedPath("Time Machine")
            }
            if lower.hasSuffix(".app") {
                let prefixPath = Self.cleanLexicalPath(NSString.path(withComponents: Array(components.prefix(index + 1))))
                let nextComponent = index + 1 < components.count ? components[index + 1] : nil
                guard isApplicationBundlePath(prefixPath, nextComponent: nextComponent) else {
                    continue
                }
                let isLastComponent = index == components.count - 1
                if !isLastComponent {
                    throw PathValidationError.insideApplicationBundle
                }
                let isInTrash = components.contains(".Trash") || components.contains(".Trashes")
                switch context {
                case .applicationBundle:
                    break
                case .cleanupOrLeftover, .directoryContents, .privacyData:
                    if !isInTrash {
                        throw PathValidationError.insideApplicationBundle
                    }
                }
            }
        }
    }

    /// The only files under `~/Library/Safari` that may ever be deleted (with `.privacyData`).
    public static let safariHistoryFileNames: [String] = [
        "History.db", "History.db-wal", "History.db-shm", "History.db-lock"
    ]

    private func isVarFoldersSessionTempPath(_ cleanPath: String) -> Bool {
        let components = (cleanPath as NSString).pathComponents
        // ["/", "private", "var", "folders", "<x>", "<y>", "T", ...]
        if components.count >= 7,
           components[1] == "private",
           components[2] == "var",
           components[3] == "folders",
           components[6] == "T" {
            return true
        }
        // ["/", "var", "folders", "<x>", "<y>", "T", ...]
        if components.count >= 6,
           components[1] == "var",
           components[2] == "folders",
           components[5] == "T" {
            return true
        }
        return false
    }

    private func isApplicationBundlePath(_ bundlePath: String, nextComponent: String?) -> Bool {
        if nextComponent == "Contents" {
            return true
        }
        if FileManager.default.fileExists(atPath: "\(bundlePath)/Contents/Info.plist")
            || FileManager.default.fileExists(atPath: "\(bundlePath)/Contents") {
            return true
        }
        let resolvedHome = resolveRealPathIfPossible(homeDirectory) ?? homeDirectory
        let appRoots = ["/Applications", "\(homeDirectory)/Applications", "\(resolvedHome)/Applications"]
        return isPath(bundlePath, withinAnyOf: appRoots, allowExactMatch: false)
    }

    private func resolvePathForContainmentCheck(_ cleanPath: String) -> String {
        if let real = resolveRealPathIfPossible(cleanPath) {
            return real
        }
        // Walk up to deepest existing ancestor (including dangling symlinks via lstat) and resolve.
        var current = cleanPath
        var trailingComponents: [String] = []
        var st = stat()
        while current != "/" && lstat(current, &st) != 0 {
            let last = (current as NSString).lastPathComponent
            trailingComponents.insert(last, at: 0)
            current = (current as NSString).deletingLastPathComponent
        }
        let baseResolved: String
        if let real = resolveRealPathIfPossible(current) {
            baseResolved = real
        } else if (st.st_mode & S_IFMT) == S_IFLNK,
                  let linkDest = try? FileManager.default.destinationOfSymbolicLink(atPath: current) {
            let parent = (current as NSString).deletingLastPathComponent
            let resolvedParent = resolveRealPathIfPossible(parent) ?? parent
            let combined = linkDest.hasPrefix("/")
                ? linkDest
                : (resolvedParent as NSString).appendingPathComponent(linkDest)
            baseResolved = Self.lexicallyResolveRelativeSegments(combined)
        } else {
            baseResolved = current
        }
        var result = baseResolved
        for component in trailingComponents {
            result = (result as NSString).appendingPathComponent(component)
        }
        return Self.cleanLexicalPath(result)
    }

    public func resolveRealPathIfPossible(_ path: String) -> String? {
        guard let cString = realpath(path, nil) else {
            return nil
        }
        defer { free(cString) }
        return String(cString: cString)
    }

    public static func cleanLexicalPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let isAbsolute = path.hasPrefix("/")
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if isAbsolute {
            return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
        }
        return parts.joined(separator: "/")
    }

    private static func lexicallyResolveRelativeSegments(_ path: String) -> String {
        let isAbsolute = path.hasPrefix("/")
        var stack: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(String(component))
        }
        if isAbsolute {
            return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
        }
        return stack.joined(separator: "/")
    }
}
