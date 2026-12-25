import Darwin
import Foundation

public enum SafeFileOps {
    public static let sizeResourceKeys: Set<URLResourceKey> = [
        .isSymbolicLinkKey,
        .isRegularFileKey,
        .isDirectoryKey,
        .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey,
        .fileSizeKey,
        .contentModificationDateKey
    ]

    /// Modification date of the item itself (a symlink's own date, never its target's).
    public static func modificationDate(at url: URL) -> Date? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return statModificationDate(st)
    }

    /// Allocated size and newest file modification date of an item, from one walk.
    public struct ItemStats: Sendable, Equatable {
        public let allocatedBytes: Int64
        /// Newest modification date of a regular file inside a directory (or of the item itself
        /// when it is not a directory, or when the directory holds no regular files).
        public let newestModificationDate: Date?

        public init(allocatedBytes: Int64, newestModificationDate: Date?) {
            self.allocatedBytes = allocatedBytes
            self.newestModificationDate = newestModificationDate
        }
    }

    /// Computes total allocated disk size without following symlinks.
    public static func allocatedSize(atPath path: String) throws -> Int64 {
        try itemStats(atPath: path, includeNewestDate: false).allocatedBytes
    }

    /// Size and newest content date in a single directory walk, never following symlinks.
    /// Scanning used to walk every folder twice (once for size, once for dates).
    public static func itemStats(atPath path: String, includeNewestDate: Bool = true) throws -> ItemStats {
        var st = stat()
        if lstat(path, &st) != 0 {
            throw posixError(errno)
        }

        let mode = st.st_mode & S_IFMT
        let topDate = includeNewestDate ? statModificationDate(st) : nil
        if mode == S_IFLNK {
            return ItemStats(allocatedBytes: Int64(st.st_blocks) * 512, newestModificationDate: topDate)
        }

        let url = URL(filePath: path)
        if mode == S_IFREG {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            let bytes = (values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? values?.fileSize).map(Int64.init)
                ?? Int64(st.st_blocks) * 512
            return ItemStats(allocatedBytes: bytes, newestModificationDate: topDate)
        }

        guard mode == S_IFDIR else {
            return ItemStats(allocatedBytes: 0, newestModificationDate: topDate)
        }

        // Verify directory can be opened without following symlinks before enumerating.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        if fd < 0 {
            throw posixError(errno)
        }
        close(fd)

        var total: Int64 = 0
        var newest: Date?
        let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(sizeResourceKeys),
            options: []
        ) { _, _ in
            // Skip unreadable children gracefully instead of aborting the whole walk.
            true
        }

        while let entry = enumerator?.nextObject() as? URL {
            if Task.isCancelled {
                break
            }
            guard let values = try? entry.resourceValues(forKeys: sizeResourceKeys) else {
                continue
            }
            // The enumerator never follows symlinks. Calling skipDescendants() here would
            // skip the rest of the *parent* directory (framework bundles put their
            // `Versions` folder after the symlinks), undercounting app sizes badly.
            if values.isSymbolicLink == true {
                continue
            }
            if values.isRegularFile == true {
                let size = values.totalFileAllocatedSize
                    ?? values.fileAllocatedSize
                    ?? values.fileSize
                    ?? 0
                total += Int64(size)
                if includeNewestDate, let date = values.contentModificationDate, newest.map({ date > $0 }) ?? true {
                    newest = date
                }
            }
        }
        return ItemStats(allocatedBytes: total, newestModificationDate: newest ?? topDate)
    }

    private static func statModificationDate(_ st: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    private static func posixError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: String(cString: strerror(code))
        ])
    }

    /// Whether the current user lacks the permissions to rename `path` into their Trash.
    ///
    /// A rename needs write access to the parent directory; when the parent has the sticky
    /// bit the user must also own the item or the parent; and moving a *directory* to a new
    /// parent also needs write access to the directory itself (its `..` entry changes).
    /// That last rule is why a `root:admin 755` app in `/Applications` cannot be trashed
    /// by an admin user even though `/Applications` itself is group-writable.
    public static func requiresPrivilegeToMove(atPath path: String, uid: uid_t = getuid()) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        if uid == 0 { return false }

        let parent = (path as NSString).deletingLastPathComponent
        if access(parent, W_OK) != 0 {
            return true
        }
        var parentStat = stat()
        if lstat(parent, &parentStat) == 0,
           (parentStat.st_mode & S_ISVTX) != 0,
           st.st_uid != uid,
           parentStat.st_uid != uid {
            return true
        }
        if (st.st_mode & S_IFMT) == S_IFDIR, access(path, W_OK) != 0 {
            return true
        }
        let userImmutable = UInt32(UF_IMMUTABLE) | UInt32(UF_APPEND)
        if (st.st_flags & userImmutable) != 0, st.st_uid != uid {
            return true
        }
        return false
    }

    /// Safely deletes an item or only the contents of a directory after re-validating PathPolicy right before acting.
    /// Uses `lstat`, `O_NOFOLLOW`, `openat`, and `unlinkat` to prevent TOCTOU symlink escapes.
    public static func deleteSafely(
        path rawPath: String,
        contentsOnly: Bool,
        policy: PathPolicy,
        context: PathValidationContext,
        dryRun: Bool
    ) -> [HelperOperationItemResult] {
        let cleanPath: String
        do {
            cleanPath = try policy.validate(path: rawPath, context: context)
        } catch {
            return [
                HelperOperationItemResult(
                    path: rawPath,
                    status: .skipped,
                    bytesAffected: 0,
                    reason: error.localizedDescription
                )
            ]
        }

        var st = stat()
        if lstat(cleanPath, &st) != 0 {
            let err = errno
            if err == ENOENT {
                return [
                    HelperOperationItemResult(
                        path: cleanPath,
                        status: .skipped,
                        bytesAffected: 0,
                        reason: "Item no longer exists."
                    )
                ]
            }
            return [
                HelperOperationItemResult(
                    path: cleanPath,
                    status: .skipped,
                    bytesAffected: 0,
                    reason: String(cString: strerror(err))
                )
            ]
        }

        let mode = st.st_mode & S_IFMT

        // The item is itself a mounted volume (a disk image or network share attached here).
        var parentStat = stat()
        if mode == S_IFDIR,
           stat((cleanPath as NSString).deletingLastPathComponent, &parentStat) == 0,
           parentStat.st_dev != st.st_dev {
            return [
                HelperOperationItemResult(path: cleanPath, status: .skipped, bytesAffected: 0, reason: mountedVolumeReason)
            ]
        }

        if dryRun {
            let estimatedBytes = (try? allocatedSize(atPath: cleanPath)) ?? 0
            return [
                HelperOperationItemResult(
                    path: cleanPath,
                    status: .dryRun,
                    bytesAffected: estimatedBytes,
                    reason: contentsOnly ? "Dry run: would clear directory contents" : "Dry run: would delete item"
                )
            ]
        }

        // Re-validate immediately before mutating (TOCTOU mitigation).
        do {
            _ = try policy.validate(path: cleanPath, context: context)
        } catch {
            return [
                HelperOperationItemResult(
                    path: cleanPath,
                    status: .skipped,
                    bytesAffected: 0,
                    reason: error.localizedDescription
                )
            ]
        }

        if mode != S_IFDIR {
            if contentsOnly {
                return [
                    HelperOperationItemResult(
                        path: cleanPath,
                        status: .skipped,
                        bytesAffected: 0,
                        reason: "Expected a directory."
                    )
                ]
            }
            // Live deletes of directories count bytes as they go; only single items need a measure up front.
            let estimatedBytes = (try? allocatedSize(atPath: cleanPath)) ?? 0
            if unlink(cleanPath) == 0 {
                return [
                    HelperOperationItemResult(
                        path: cleanPath,
                        status: .deleted,
                        bytesAffected: estimatedBytes
                    )
                ]
            } else {
                return [
                    HelperOperationItemResult(
                        path: cleanPath,
                        status: .skipped,
                        bytesAffected: 0,
                        reason: String(cString: strerror(errno))
                    )
                ]
            }
        }

        let dirFD = open(cleanPath, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        if dirFD < 0 {
            return [
                HelperOperationItemResult(
                    path: cleanPath,
                    status: .skipped,
                    bytesAffected: 0,
                    reason: String(cString: strerror(errno))
                )
            ]
        }

        var skippedChildren: [HelperOperationItemResult] = []
        var freedBytes: Int64 = 0
        clearDirectoryContents(
            dirFD: dirFD,
            dirPath: cleanPath,
            device: st.st_dev,
            freedBytes: &freedBytes,
            skipped: &skippedChildren
        )
        close(dirFD)

        var results: [HelperOperationItemResult] = []
        if contentsOnly {
            if freedBytes > 0 || skippedChildren.isEmpty {
                results.append(
                    HelperOperationItemResult(
                        path: cleanPath,
                        status: .deleted,
                        bytesAffected: freedBytes
                    )
                )
            }
            results.append(contentsOf: skippedChildren)
            return results
        }

        if rmdir(cleanPath) == 0 {
            results.append(
                HelperOperationItemResult(
                    path: cleanPath,
                    status: .deleted,
                    bytesAffected: freedBytes
                )
            )
            results.append(contentsOf: skippedChildren)
        } else {
            let reason = String(cString: strerror(errno))
            if freedBytes > 0 {
                results.append(
                    HelperOperationItemResult(
                        path: cleanPath,
                        status: .deleted,
                        bytesAffected: freedBytes
                    )
                )
            }
            results.append(contentsOf: skippedChildren)
            results.append(
                HelperOperationItemResult(
                    path: cleanPath,
                    status: .skipped,
                    bytesAffected: 0,
                    reason: reason
                )
            )
        }
        return results
    }

    /// Gives an item and everything inside it to `uid`/`gid`, as root, in a folder that user controls.
    ///
    /// Works on open directories and never follows a symlink, so a folder swapped for a link halfway
    /// cannot redirect it. Children come before their folder: a root-owned folder stays closed to the
    /// user until its content is done. Files with more than one hard link keep their owner, because
    /// the other name can be a system file.
    public static func changeOwner(atPath path: String, uid: uid_t, gid: gid_t) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            // A symlink (or something unreadable): only the item itself can change hands.
            var st = stat()
            if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                lchown(path, uid, gid)
            }
            return
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            changeOwnerOfContents(dirFD: fd, device: st.st_dev, uid: uid, gid: gid)
        } else if st.st_nlink > 1 {
            return
        }
        fchown(fd, uid, gid)
    }

    private static func changeOwnerOfContents(dirFD: Int32, device: dev_t, uid: uid_t, gid: gid_t) {
        for name in entryNames(dirFD: dirFD) ?? [] {
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_dev == device else { continue }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                let subFD = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
                guard subFD >= 0 else { continue }
                changeOwnerOfContents(dirFD: subFD, device: device, uid: uid, gid: gid)
                fchown(subFD, uid, gid)
                close(subFD)
            } else if st.st_nlink <= 1 {
                fchownat(dirFD, name, uid, gid, AT_SYMLINK_NOFOLLOW)
            }
        }
    }

    /// Names in an open directory, without `.` and `..`. Nil (with `errno` set) when it cannot be read.
    private static func entryNames(dirFD: Int32) -> [String]? {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else { return nil }
        guard let dirStream = fdopendir(dupFD) else {
            let code = errno
            close(dupFD)
            errno = code
            return nil
        }
        defer { closedir(dirStream) }
        var names: [String] = []
        while let entryPtr = readdir(dirStream) {
            let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                names.append(name)
            }
        }
        return names
    }

    static let mountedVolumeReason = "Another volume is mounted here."

    /// Deletes everything below `dirFD` that is on `device`; never descends into a mounted volume.
    private static func clearDirectoryContents(
        dirFD: Int32,
        dirPath: String,
        device: dev_t,
        freedBytes: inout Int64,
        skipped: inout [HelperOperationItemResult]
    ) {
        // Read every name first, then delete. Unlinking entries while readdir() walks the same
        // stream is unspecified by POSIX and skips entries on some file systems (SMB, large APFS folders).
        guard let names = entryNames(dirFD: dirFD) else {
            skipped.append(
                HelperOperationItemResult(
                    path: dirPath,
                    status: .skipped,
                    bytesAffected: 0,
                    reason: String(cString: strerror(errno))
                )
            )
            return
        }

        for name in names {
            let childPath = "\(dirPath)/\(name)"
            var childStat = stat()
            if fstatat(dirFD, name, &childStat, AT_SYMLINK_NOFOLLOW) != 0 {
                skipped.append(
                    HelperOperationItemResult(
                        path: childPath,
                        status: .skipped,
                        bytesAffected: 0,
                        reason: String(cString: strerror(errno))
                    )
                )
                continue
            }

            let childMode = childStat.st_mode & S_IFMT
            if childMode == S_IFDIR {
                guard childStat.st_dev == device else {
                    skipped.append(
                        HelperOperationItemResult(
                            path: childPath,
                            status: .skipped,
                            bytesAffected: 0,
                            reason: mountedVolumeReason
                        )
                    )
                    continue
                }
                let subFD = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
                if subFD < 0 {
                    skipped.append(
                        HelperOperationItemResult(
                            path: childPath,
                            status: .skipped,
                            bytesAffected: 0,
                            reason: String(cString: strerror(errno))
                        )
                    )
                    continue
                }
                clearDirectoryContents(
                    dirFD: subFD,
                    dirPath: childPath,
                    device: device,
                    freedBytes: &freedBytes,
                    skipped: &skipped
                )
                close(subFD)

                if unlinkat(dirFD, name, AT_REMOVEDIR) != 0 {
                    skipped.append(
                        HelperOperationItemResult(
                            path: childPath,
                            status: .skipped,
                            bytesAffected: 0,
                            reason: String(cString: strerror(errno))
                        )
                    )
                }
            } else {
                let childBytes = childMode == S_IFREG ? Int64(childStat.st_blocks) * 512 : 0
                if unlinkat(dirFD, name, 0) == 0 {
                    freedBytes += childBytes
                } else {
                    skipped.append(
                        HelperOperationItemResult(
                            path: childPath,
                            status: .skipped,
                            bytesAffected: 0,
                            reason: String(cString: strerror(errno))
                        )
                    )
                }
            }
        }
    }
}
