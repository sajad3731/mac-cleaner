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

    public static func modificationDate(at url: URL) -> Date? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        if let date = values?.contentModificationDate {
            return date
        }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }

    /// Computes total allocated disk size without following symlinks.
    public static func allocatedSize(atPath path: String) throws -> Int64 {
        var st = stat()
        if lstat(path, &st) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(errno))
            ])
        }

        let mode = st.st_mode & S_IFMT
        if mode == S_IFLNK {
            return Int64(st.st_blocks) * 512
        }

        let url = URL(filePath: path)
        if mode == S_IFREG {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            if let allocated = values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? values?.fileSize {
                return Int64(allocated)
            }
            return Int64(st.st_blocks) * 512
        }

        guard mode == S_IFDIR else {
            return 0
        }

        // Verify directory can be opened without following symlinks before enumerating.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        if fd < 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(errno))
            ])
        }
        close(fd)

        var total: Int64 = 0
        let keysArray = Array(sizeResourceKeys)
        let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: keysArray,
            options: []
        ) { _, error in
            // Skip unreadable children gracefully instead of aborting the whole walk.
            _ = error
            return true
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
            }
        }
        return total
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

        let estimatedBytes = (try? allocatedSize(atPath: cleanPath)) ?? 0

        if dryRun {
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

        let mode = st.st_mode & S_IFMT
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

    private static func clearDirectoryContents(
        dirFD: Int32,
        dirPath: String,
        freedBytes: inout Int64,
        skipped: inout [HelperOperationItemResult]
    ) {
        let dupFD = dup(dirFD)
        guard dupFD >= 0, let dirStream = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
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
        defer { closedir(dirStream) }

        while let entryPtr = readdir(dirStream) {
            var nameBuf = entryPtr.pointee.d_name
            let name = withUnsafePointer(to: &nameBuf) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }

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
