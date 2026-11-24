import Darwin
import Foundation
import ServiceManagement

public enum PermissionsService {
    public static let fullDiskAccessSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    /// Checks whether the app currently has Full Disk Access by probing TCC-protected paths.
    /// Distinguishes `EPERM`/`EACCES` (TCC denied) from `ENOENT` (file/folder absent).
    public static func hasFullDiskAccess(homeDirectory: String = NSHomeDirectory()) -> Bool {
        let candidateFiles = [
            "\(homeDirectory)/Library/Safari/Bookmarks.plist",
            "\(homeDirectory)/Library/Safari/CloudTabs.db",
            "\(homeDirectory)/Library/Mail/V10",
            "\(homeDirectory)/Library/Containers/com.apple.stocks/Data/Library/Preferences/com.apple.stocks.plist"
        ]
        let candidateDirs = [
            "\(homeDirectory)/Library/Safari",
            "\(homeDirectory)/Library/Mail",
            "\(homeDirectory)/Library/Containers/com.apple.stocks",
            "\(homeDirectory)/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"
        ]

        var sawExplicitReadSuccess = false

        for filePath in candidateFiles {
            var st = stat()
            if lstat(filePath, &st) == 0 {
                let fd = open(filePath, O_RDONLY)
                if fd >= 0 {
                    close(fd)
                    sawExplicitReadSuccess = true
                    return true
                }
                if errno == EPERM || errno == EACCES {
                    return false
                }
            } else if errno == EPERM || errno == EACCES {
                return false
            }
        }

        for dirPath in candidateDirs {
            var st = stat()
            if lstat(dirPath, &st) == 0 {
                if let dir = opendir(dirPath) {
                    closedir(dir)
                    sawExplicitReadSuccess = true
                } else if errno == EPERM || errno == EACCES {
                    return false
                }
            } else if errno == EPERM || errno == EACCES {
                return false
            }
        }

        return sawExplicitReadSuccess
    }

    public static func isLaunchAtLoginEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } else {
            if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}
