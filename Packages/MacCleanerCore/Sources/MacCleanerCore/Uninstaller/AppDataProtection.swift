import Darwin
import Foundation
import MacCleanerShared

/// Since macOS 14 every app's data container (`~/Library/Containers/<bundle ID>`) is protected
/// App Data. Another app may only move or delete it with Full Disk Access, even though the
/// folder belongs to the user; without it the move fails with a permission error.
public enum AppDataProtection {
    public static let fullDiskAccessReason =
        "macOS protects other apps' data folders. Turn on Full Disk Access for Mac Cleaner in System Settings → Privacy & Security → Full Disk Access, then choose Retry Failed Items."

    /// Whether `path` is an app data container or lies inside one.
    public static func isProtectedContainer(_ path: String) -> Bool {
        let parts = PathPolicy.cleanLexicalPath(path).split(separator: "/")
        guard let index = parts.firstIndex(of: "Containers"),
              index >= 1, parts[index - 1] == "Library",
              index + 1 < parts.count else {
            return false
        }
        return true
    }

    /// Permission refusals from FileManager, NSWorkspace, or POSIX calls (including nested underlying errors).
    public static func isPermissionError(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        while let nsError = current {
            if nsError.domain == NSCocoaErrorDomain,
               nsError.code == NSFileWriteNoPermissionError || nsError.code == NSFileReadNoPermissionError {
                return true
            }
            if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(EPERM) || nsError.code == Int(EACCES) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// The reason shown for a failed Trash move: a Full Disk Access hint for protected containers.
    public static func failureReason(for path: String, error: any Error) -> String {
        if isProtectedContainer(path), isPermissionError(error) {
            return fullDiskAccessReason
        }
        return error.localizedDescription
    }
}

extension LeftoverItem {
    /// Moving this item needs Full Disk Access (it is another app's data container).
    public var needsFullDiskAccess: Bool {
        kind != .packageReceipt && AppDataProtection.isProtectedContainer(path)
    }
}

extension UninstallReport {
    /// Failed items that only need Full Disk Access to be removed on a retry.
    public var failedForMissingFullDiskAccess: [UninstallOutcomeItem] {
        failedItems.filter { item in
            if case .failed(let reason) = item.status {
                return reason == AppDataProtection.fullDiskAccessReason
            }
            return false
        }
    }
}
