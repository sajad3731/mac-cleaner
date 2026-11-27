import Darwin
import Foundation

public enum HelperValidationError: Error, LocalizedError, Equatable, Sendable {
    case invalidUID
    case invalidTrashDirectory(String)
    case invalidLaunchDaemonPath(String)
    case invalidPackageIdentifier(String)
    case processExecutionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidUID:
            return "Invalid target user ID."
        case .invalidTrashDirectory(let reason):
            return "Unable to access user Trash safely: \(reason)"
        case .invalidLaunchDaemonPath(let reason):
            return "Invalid launch daemon plist path: \(reason)"
        case .invalidPackageIdentifier(let reason):
            return "Invalid package receipt identifier: \(reason)"
        case .processExecutionFailed(let reason):
            return reason
        }
    }
}

/// Performs independent path and argument validation inside MacCleanerHelper (and tests).
/// Never trusts caller-supplied validation.
public struct HelperOperationValidator: Sendable {
    public let cleanupRoots: [String]
    public let uninstallerRoots: [String]
    public let launchDaemonsRoot: String

    public init(
        cleanupRoots: [String] = PathPolicy.systemAllowedCleanupRoots,
        uninstallerRoots: [String] = PathPolicy.systemAllowedUninstallerRoots,
        launchDaemonsRoot: String = "/Library/LaunchDaemons"
    ) {
        self.cleanupRoots = cleanupRoots.map(PathPolicy.cleanLexicalPath)
        self.uninstallerRoots = uninstallerRoots.map(PathPolicy.cleanLexicalPath)
        self.launchDaemonsRoot = PathPolicy.cleanLexicalPath(launchDaemonsRoot)
    }

    public func sizeOfItems(paths: [String]) -> HelperSizeReport {
        let policy = PathPolicy()
        let combinedRoots = cleanupRoots + uninstallerRoots

        var totalBytes: Int64 = 0
        var sizesByPath: [String: Int64] = [:]
        var skipped: [String: String] = [:]

        for rawPath in paths {
            do {
                let validPath: String
                do {
                    validPath = try policy.validate(
                        path: rawPath,
                        context: .cleanupOrLeftover(allowedRoots: combinedRoots)
                    )
                } catch PathValidationError.outsideAllowedRoots {
                    validPath = try policy.validate(
                        path: rawPath,
                        context: .directoryContents(allowedRoots: combinedRoots)
                    )
                }
                let size = try SafeFileOps.allocatedSize(atPath: validPath)
                sizesByPath[validPath] = size
                totalBytes += size
            } catch {
                skipped[rawPath] = error.localizedDescription
            }
        }

        return HelperSizeReport(
            totalBytes: totalBytes,
            sizesByPath: sizesByPath,
            skippedReasons: skipped
        )
    }

    public func removeContents(ofAllowlistedDirectory rawPath: String, dryRun: Bool) -> [HelperOperationItemResult] {
        let policy = PathPolicy()
        return SafeFileOps.deleteSafely(
            path: rawPath,
            contentsOnly: true,
            policy: policy,
            context: .directoryContents(allowedRoots: cleanupRoots),
            dryRun: dryRun
        )
    }

    public func removeItems(paths: [String], dryRun: Bool) -> [HelperOperationItemResult] {
        let policy = PathPolicy()
        var results: [HelperOperationItemResult] = []
        for rawPath in paths {
            let itemResults = SafeFileOps.deleteSafely(
                path: rawPath,
                contentsOnly: false,
                policy: policy,
                context: .cleanupOrLeftover(allowedRoots: cleanupRoots),
                dryRun: dryRun
            )
            results.append(contentsOf: itemResults)
        }
        return results
    }

    public func moveToUserTrash(
        path rawPath: String,
        uid: UInt32,
        trashDirectoryOverride: String? = nil,
        chownEnabled: Bool = true,
        dryRun: Bool
    ) -> [HelperOperationItemResult] {
        let policy = PathPolicy()
        let validSource: String
        do {
            validSource = try policy.validate(
                path: rawPath,
                context: .cleanupOrLeftover(allowedRoots: uninstallerRoots)
            )
        } catch {
            return [
                HelperOperationItemResult(
                    path: rawPath,
                    status: .skipped,
                    reason: error.localizedDescription
                )
            ]
        }

        var sourceStat = stat()
        guard lstat(validSource, &sourceStat) == 0 else {
            return [
                HelperOperationItemResult(
                    path: validSource,
                    status: .skipped,
                    reason: String(cString: strerror(errno))
                )
            ]
        }

        let sourceBytes = (try? SafeFileOps.allocatedSize(atPath: validSource)) ?? 0

        let trashDir: String
        let targetUID: uid_t
        let targetGID: gid_t

        do {
            if let trashDirectoryOverride {
                trashDir = PathPolicy.cleanLexicalPath(trashDirectoryOverride)
                targetUID = uid
                targetGID = getgid()
            } else {
                guard uid >= 500, let pwd = getpwuid(uid), let dirPtr = pwd.pointee.pw_dir else {
                    throw HelperValidationError.invalidUID
                }
                let userHome = String(cString: dirPtr)
                trashDir = PathPolicy.cleanLexicalPath("\(userHome)/.Trash")
                targetUID = pwd.pointee.pw_uid
                targetGID = pwd.pointee.pw_gid
            }

            try ensureSafeTrashDirectory(
                at: trashDir,
                uid: targetUID,
                gid: targetGID,
                chownEnabled: chownEnabled
            )
        } catch {
            return [
                HelperOperationItemResult(
                    path: validSource,
                    status: .skipped,
                    reason: error.localizedDescription
                )
            ]
        }

        let destinationPath = uniqueTrashDestination(forSource: validSource, insideTrash: trashDir)

        if dryRun {
            return [
                HelperOperationItemResult(
                    path: validSource,
                    destinationPath: destinationPath,
                    status: .dryRun,
                    bytesAffected: sourceBytes,
                    reason: "Dry run: would move root item to user Trash"
                )
            ]
        }

        // TOCTOU re-validation immediately prior to move.
        do {
            _ = try policy.validate(
                path: validSource,
                context: .cleanupOrLeftover(allowedRoots: uninstallerRoots)
            )
        } catch {
            return [
                HelperOperationItemResult(
                    path: validSource,
                    status: .skipped,
                    reason: error.localizedDescription
                )
            ]
        }

        do {
            try FileManager.default.moveItem(atPath: validSource, toPath: destinationPath)
            if chownEnabled {
                recursivelyLchown(atPath: destinationPath, uid: targetUID, gid: targetGID)
            }
            return [
                HelperOperationItemResult(
                    path: validSource,
                    destinationPath: destinationPath,
                    status: .trashed,
                    bytesAffected: sourceBytes
                )
            ]
        } catch {
            return [
                HelperOperationItemResult(
                    path: validSource,
                    status: .skipped,
                    reason: error.localizedDescription
                )
            ]
        }
    }

    public func validateBootoutLaunchDaemon(plistPath rawPath: String) throws -> String {
        let policy = PathPolicy()
        let clean = try policy.validate(
            path: rawPath,
            context: .cleanupOrLeftover(allowedRoots: [launchDaemonsRoot])
        )
        guard clean.hasSuffix(".plist") else {
            throw HelperValidationError.invalidLaunchDaemonPath("Path must end with .plist")
        }
        let filename = (clean as NSString).lastPathComponent
        guard filename != AppConstants.helperPlistName else {
            throw HelperValidationError.invalidLaunchDaemonPath("Cannot boot out Mac Cleaner's own helper.")
        }
        var st = stat()
        if lstat(clean, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw HelperValidationError.invalidLaunchDaemonPath("LaunchDaemon plist cannot be a symlink.")
        }
        return clean
    }

    public func validatePackageReceiptID(_ rawPkgID: String) throws -> String {
        let pkgID = rawPkgID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pkgID.isEmpty, pkgID.count <= 256 else {
            throw HelperValidationError.invalidPackageIdentifier("Package ID length is invalid.")
        }
        guard !pkgID.hasPrefix("-"), !pkgID.hasPrefix("."), !pkgID.contains("..") else {
            throw HelperValidationError.invalidPackageIdentifier("Package ID contains disallowed prefix or '..'.")
        }
        guard pkgID.contains(".") else {
            throw HelperValidationError.invalidPackageIdentifier("Package ID must be reverse-DNS formatted.")
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard pkgID.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw HelperValidationError.invalidPackageIdentifier("Package ID contains illegal characters.")
        }
        return pkgID
    }

    private func ensureSafeTrashDirectory(
        at trashDir: String,
        uid: uid_t,
        gid: gid_t,
        chownEnabled: Bool
    ) throws {
        var st = stat()
        if lstat(trashDir, &st) == 0 {
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK {
                throw HelperValidationError.invalidTrashDirectory("Trash directory cannot be a symlink.")
            }
            guard mode == S_IFDIR else {
                throw HelperValidationError.invalidTrashDirectory("Trash path is not a directory.")
            }
            let fd = open(trashDir, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
            guard fd >= 0 else {
                throw HelperValidationError.invalidTrashDirectory(String(cString: strerror(errno)))
            }
            close(fd)
        } else {
            try FileManager.default.createDirectory(atPath: trashDir, withIntermediateDirectories: true)
            if chownEnabled {
                lchown(trashDir, uid, gid)
            }
        }
    }

    private func uniqueTrashDestination(forSource sourcePath: String, insideTrash trashDir: String) -> String {
        let nsName = (sourcePath as NSString).lastPathComponent as NSString
        let baseName = nsName.deletingPathExtension
        let ext = nsName.pathExtension
        // lstat, not fileExists: a dangling symlink of the same name still blocks the rename.
        func isFree(_ candidate: String) -> Bool {
            var st = stat()
            return lstat(candidate, &st) != 0
        }
        let initial = "\(trashDir)/\(nsName)"
        if isFree(initial) {
            return initial
        }

        var counter = 2
        while counter < 10_000 {
            let candidateName = ext.isEmpty ? "\(baseName) \(counter)" : "\(baseName) \(counter).\(ext)"
            let candidate = "\(trashDir)/\(candidateName)"
            if isFree(candidate) {
                return candidate
            }
            counter += 1
        }
        let fallbackSuffix = UUID().uuidString.prefix(8)
        let fallbackName = ext.isEmpty ? "\(baseName)-\(fallbackSuffix)" : "\(baseName)-\(fallbackSuffix).\(ext)"
        return "\(trashDir)/\(fallbackName)"
    }

    private func recursivelyLchown(atPath rootPath: String, uid: uid_t, gid: gid_t) {
        rootPath.withCString { cPath in
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup(cPath), nil]
            defer { free(argv[0]) }
            guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
                lchown(rootPath, uid, gid)
                return
            }
            defer { fts_close(fts) }
            while let entry = fts_read(fts) {
                if entry.pointee.fts_info == FTS_DP { continue }
                if let pathPtr = entry.pointee.fts_path {
                    lchown(pathPtr, uid, gid)
                }
            }
        }
    }
}
