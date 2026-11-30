import Darwin
import Foundation
import MacCleanerShared
import SQLite3

/// One decision in a TCC database: an app allowed or denied a protected resource.
public struct PermissionGrant: Sendable, Identifiable, Hashable {
    public enum Database: String, Sendable {
        /// `~/Library/Application Support/com.apple.TCC/TCC.db`
        case user
        /// `/Library/Application Support/com.apple.TCC/TCC.db` (root-owned)
        case system
    }

    public enum Access: Sendable, Hashable {
        case denied
        case allowed
        case limited
        case other(Int)

        init(authValue: Int) {
            switch authValue {
            case 0: self = .denied
            case 2: self = .allowed
            case 3: self = .limited
            default: self = .other(authValue)
            }
        }
    }

    public var id: String { "\(database.rawValue)|\(service)|\(client)|\(target ?? "")" }
    /// Raw TCC service, such as `kTCCServiceCamera`.
    public let service: String
    /// Bundle ID, or an executable path when `clientIsPath`.
    public let client: String
    public let clientIsPath: Bool
    public let access: Access
    /// For Automation: the app being controlled.
    public let target: String?
    public let lastModified: Date?
    public let database: Database

    public init(service: String, client: String, clientIsPath: Bool, access: Access, target: String?, lastModified: Date?, database: Database) {
        self.service = service
        self.client = client
        self.clientIsPath = clientIsPath
        self.access = access
        self.target = target
        self.lastModified = lastModified
        self.database = database
    }

    /// `tccutil reset` takes a bundle ID; path clients can only be changed in System Settings.
    public var canReset: Bool {
        !clientIsPath && PermissionServiceInfo.tccutilName(for: service) != nil
    }

    public var info: PermissionServiceInfo { PermissionServiceInfo.forService(service) }
}

public struct PermissionServiceInfo: Sendable, Hashable {
    public let title: String
    public let systemImage: String
    /// `Privacy_*` anchor of System Settings → Privacy & Security.
    public let settingsAnchor: String?

    public var settingsURL: URL {
        let anchor = settingsAnchor.map { "?\($0)" } ?? ""
        return URL(string: "x-apple.systempreferences:com.apple.preference.security\(anchor)")!
    }

    static let known: [String: PermissionServiceInfo] = [
        "kTCCServiceCamera": .init(title: "Camera", systemImage: "camera", settingsAnchor: "Privacy_Camera"),
        "kTCCServiceMicrophone": .init(title: "Microphone", systemImage: "mic", settingsAnchor: "Privacy_Microphone"),
        "kTCCServiceScreenCapture": .init(title: "Screen & System Audio Recording", systemImage: "rectangle.dashed.badge.record", settingsAnchor: "Privacy_ScreenCapture"),
        "kTCCServiceAccessibility": .init(title: "Accessibility", systemImage: "accessibility", settingsAnchor: "Privacy_Accessibility"),
        "kTCCServiceSystemPolicyAllFiles": .init(title: "Full Disk Access", systemImage: "internaldrive", settingsAnchor: "Privacy_AllFiles"),
        "kTCCServiceListenEvent": .init(title: "Input Monitoring", systemImage: "keyboard", settingsAnchor: "Privacy_ListenEvent"),
        "kTCCServicePostEvent": .init(title: "Control Input (Accessibility)", systemImage: "cursorarrow.click", settingsAnchor: "Privacy_Accessibility"),
        "kTCCServiceAppleEvents": .init(title: "Automation", systemImage: "gearshape.arrow.triangle.2.circlepath", settingsAnchor: "Privacy_Automation"),
        "kTCCServiceAddressBook": .init(title: "Contacts", systemImage: "person.crop.circle", settingsAnchor: "Privacy_Contacts"),
        "kTCCServiceCalendar": .init(title: "Calendars", systemImage: "calendar", settingsAnchor: "Privacy_Calendars"),
        "kTCCServiceReminders": .init(title: "Reminders", systemImage: "checklist", settingsAnchor: "Privacy_Reminders"),
        "kTCCServicePhotos": .init(title: "Photos", systemImage: "photo.on.rectangle", settingsAnchor: "Privacy_Photos"),
        "kTCCServiceMediaLibrary": .init(title: "Media & Apple Music", systemImage: "music.note", settingsAnchor: "Privacy_Media"),
        "kTCCServiceBluetoothAlways": .init(title: "Bluetooth", systemImage: "dot.radiowaves.left.and.right", settingsAnchor: "Privacy_Bluetooth"),
        "kTCCServiceSpeechRecognition": .init(title: "Speech Recognition", systemImage: "waveform", settingsAnchor: "Privacy_SpeechRecognition"),
        "kTCCServiceFocusStatus": .init(title: "Focus", systemImage: "moon", settingsAnchor: "Privacy_Focus"),
        "kTCCServiceDeveloperTool": .init(title: "Developer Tools", systemImage: "hammer", settingsAnchor: "Privacy_DevTools"),
        "kTCCServiceSystemPolicyAppBundles": .init(title: "App Management", systemImage: "app.badge", settingsAnchor: "Privacy_AppBundles"),
        "kTCCServiceSystemPolicyAppData": .init(title: "App Data", systemImage: "square.stack.3d.up", settingsAnchor: "Privacy_AppData"),
        "kTCCServiceSystemPolicyDesktopFolder": .init(title: "Desktop Folder", systemImage: "menubar.dock.rectangle", settingsAnchor: "Privacy_FilesAndFolders"),
        "kTCCServiceSystemPolicyDocumentsFolder": .init(title: "Documents Folder", systemImage: "doc", settingsAnchor: "Privacy_FilesAndFolders"),
        "kTCCServiceSystemPolicyDownloadsFolder": .init(title: "Downloads Folder", systemImage: "arrow.down.circle", settingsAnchor: "Privacy_FilesAndFolders"),
        "kTCCServiceSystemPolicyNetworkVolumes": .init(title: "Network Volumes", systemImage: "network", settingsAnchor: "Privacy_FilesAndFolders"),
        "kTCCServiceSystemPolicyRemovableVolumes": .init(title: "Removable Volumes", systemImage: "externaldrive", settingsAnchor: "Privacy_FilesAndFolders"),
        "kTCCServiceFileProviderDomain": .init(title: "File Provider", systemImage: "icloud", settingsAnchor: "Privacy_FilesAndFolders"),
        "kTCCServiceLocation": .init(title: "Location", systemImage: "location", settingsAnchor: "Privacy_LocationServices"),
        "kTCCServiceEndpointSecurityClient": .init(title: "Endpoint Security", systemImage: "shield", settingsAnchor: "Privacy_AllFiles"),
        "kTCCServiceWebBrowserPublicKeyCredential": .init(title: "Passkeys Access for Web Browsers", systemImage: "person.badge.key", settingsAnchor: nil)
    ]

    /// System-internal services that System Settings does not show.
    static let hidden: Set<String> = ["kTCCServiceLiverpool", "kTCCServiceUbiquity", "kTCCServiceShareKit"]

    public static func forService(_ service: String) -> PermissionServiceInfo {
        if let info = known[service] { return info }
        let short = service.hasPrefix("kTCCService") ? String(service.dropFirst("kTCCService".count)) : service
        return PermissionServiceInfo(title: short, systemImage: "lock.shield", settingsAnchor: nil)
    }

    public static func isHidden(_ service: String) -> Bool {
        hidden.contains(service)
    }

    /// `kTCCServiceCamera` → `Camera`, the name `tccutil` takes. Only plain identifiers are passed on.
    public static func tccutilName(for service: String) -> String? {
        guard service.hasPrefix("kTCCService") else { return nil }
        let name = String(service.dropFirst("kTCCService".count))
        let allowed = CharacterSet.alphanumerics
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({ allowed.contains($0) && $0.isASCII }) else { return nil }
        return name
    }
}

public enum PermissionReadError: Error, LocalizedError, Equatable {
    /// macOS hides TCC.db from apps without Full Disk Access.
    case needsFullDiskAccess
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .needsFullDiskAccess:
            return "Reading app permissions needs Full Disk Access."
        case .unreadable(let message):
            return message
        }
    }
}

public enum PermissionsReader {
    public static let userDatabasePath = "\(NSHomeDirectory())/Library/Application Support/com.apple.TCC/TCC.db"
    public static let systemDatabasePath = "/Library/Application Support/com.apple.TCC/TCC.db"

    /// Reads both databases. Throws `.needsFullDiskAccess` only when neither can be read.
    public static func readAll(
        userDatabase: String = userDatabasePath,
        systemDatabase: String = systemDatabasePath,
        includeApple: Bool = false,
        excludingClients: Set<String> = [AppConstants.bundleIdentifier]
    ) throws -> [PermissionGrant] {
        var grants: [PermissionGrant] = []
        var firstError: Error?
        var anyRead = false
        for (path, database) in [(userDatabase, PermissionGrant.Database.user), (systemDatabase, .system)] {
            do {
                grants += try read(databasePath: path, database: database)
                anyRead = true
            } catch {
                firstError = firstError ?? error
            }
        }
        if !anyRead, let firstError { throw firstError }
        return grants.filter { grant in
            !PermissionServiceInfo.isHidden(grant.service)
                && !excludingClients.contains(grant.client)
                && (includeApple || !grant.client.hasPrefix("com.apple."))
                && (includeApple || !Self.isAppleSystemPath(grant.client))
        }
    }

    /// Tools that ship with macOS. `/usr/local` belongs to the user, so it is not included.
    static func isAppleSystemPath(_ client: String) -> Bool {
        ["/System/", "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/bin/", "/sbin/"].contains { client.hasPrefix($0) }
    }

    public static func read(databasePath: String, database: PermissionGrant.Database) throws -> [PermissionGrant] {
        var st = stat()
        guard lstat(databasePath, &st) == 0 else {
            // Without Full Disk Access even the folder is hidden: EPERM instead of ENOENT.
            throw errno == ENOENT ? PermissionReadError.unreadable("\(databasePath) does not exist.") : PermissionReadError.needsFullDiskAccess
        }
        var handle: OpaquePointer?
        let uri = "file:\(databasePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? databasePath)?mode=ro"
        var status = sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        if status != SQLITE_OK {
            sqlite3_close(handle)
            handle = nil
            // Without write access to the -shm file a WAL database opens only as immutable.
            let immutable = "file:\(databasePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? databasePath)?immutable=1"
            status = sqlite3_open_v2(immutable, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        }
        guard status == SQLITE_OK, let db = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error \(status)"
            sqlite3_close(handle)
            let denied = status == SQLITE_AUTH || status == SQLITE_PERM
                || (status == SQLITE_CANTOPEN && !FileManager.default.isReadableFile(atPath: databasePath))
            throw denied ? PermissionReadError.needsFullDiskAccess : PermissionReadError.unreadable(message)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        let sql = "SELECT service, client, client_type, auth_value, indirect_object_identifier, last_modified FROM access"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            let message = String(cString: sqlite3_errmsg(db))
            if message.localizedCaseInsensitiveContains("authorization denied") {
                throw PermissionReadError.needsFullDiskAccess
            }
            throw PermissionReadError.unreadable(message)
        }
        defer { sqlite3_finalize(statement) }

        var grants: [PermissionGrant] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let service = text(statement, 0), let client = text(statement, 1) else { continue }
            let target = text(statement, 4).flatMap { $0 == "UNUSED" || $0.isEmpty ? nil : $0 }
            let modified = sqlite3_column_type(statement, 5) == SQLITE_NULL
                ? nil
                : Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 5)))
            grants.append(PermissionGrant(
                service: service,
                client: client,
                clientIsPath: sqlite3_column_int(statement, 2) == 1,
                access: PermissionGrant.Access(authValue: Int(sqlite3_column_int(statement, 3))),
                target: target,
                lastModified: modified,
                database: database
            ))
        }
        return grants
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }
}

/// Runs `/usr/bin/tccutil`. A protocol so tests never change real permissions.
public protocol TCCUtilRunning: Sendable {
    func reset(service: String, bundleID: String) -> LaunchctlResult
}

public struct LiveTCCUtil: TCCUtilRunning {
    public init() {}

    public func reset(service: String, bundleID: String) -> LaunchctlResult {
        do {
            let output = try ProcessRunner.run("/usr/bin/tccutil", arguments: ["reset", service, bundleID])
            return LaunchctlResult(status: output.status, output: output.standardOutputText, error: output.standardErrorText)
        } catch {
            return LaunchctlResult(status: -1, error: error.localizedDescription)
        }
    }
}

/// Resets permissions so the app has to ask again. Entries in the system database need root,
/// so they go through one administrator authorization.
public actor PermissionResetService {
    private let tccutil: any TCCUtilRunning
    private let adminRunner: any AdministratorScriptRunning

    public init(tccutil: any TCCUtilRunning = LiveTCCUtil(), adminRunner: any AdministratorScriptRunning = LiveAdministratorScriptRunner()) {
        self.tccutil = tccutil
        self.adminRunner = adminRunner
    }

    public func reset(
        _ grants: [PermissionGrant],
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil
    ) async throws -> StartupRemovalReport {
        let logger = try ActionLogger(operationName: "App Permissions", isDryRun: dryRun, logsDirectory: logsDirectory)
        var done: [String] = []
        var failures: [StartupActionFailure] = []
        var rootJobs: [(grant: PermissionGrant, service: String)] = []
        // tccutil resets every entry of a service for an app at once, so run each pair once.
        var seen = Set<String>()

        for grant in grants {
            let path = "\(grant.service) \(grant.client)"
            guard grant.canReset, let service = PermissionServiceInfo.tccutilName(for: grant.service),
                  Self.isValidBundleID(grant.client) else {
                let reason = "Change this one in System Settings → Privacy & Security."
                await logger.log(action: "SKIPPED", path: path, reason: reason)
                failures.append(StartupActionFailure(name: grant.client, path: path, reason: reason))
                continue
            }
            let key = "\(grant.database.rawValue)|\(service)|\(grant.client)"
            guard seen.insert(key).inserted else {
                done.append(grant.id)
                continue
            }
            if dryRun {
                await logger.log(action: "RESET_PERMISSION", path: path, reason: "Dry run: would run tccutil reset \(service) \(grant.client)")
                done.append(grant.id)
                continue
            }
            if grant.database == .system {
                rootJobs.append((grant, service))
                continue
            }
            let runner = tccutil
            let result = await Task.detached { runner.reset(service: service, bundleID: grant.client) }.value
            if result.status == 0 {
                await logger.log(action: "RESET_PERMISSION", path: path)
                done.append(grant.id)
            } else {
                let reason = Self.friendlyReason(result.message, status: result.status)
                await logger.log(action: "FAILED", path: path, reason: reason)
                failures.append(StartupActionFailure(name: grant.client, path: path, reason: reason))
            }
        }

        if !rootJobs.isEmpty {
            let script = rootJobs.enumerated().map { index, job in
                "/usr/bin/tccutil reset \(PrivilegedScriptBuilder.shellQuote(job.service)) \(PrivilegedScriptBuilder.shellQuote(job.grant.client)) >/dev/null 2>&1 && echo \"MCOK \(index)\" || echo \"MCFAIL \(index)\""
            }.joined(separator: "\n")
            let prompt = "Mac Cleaner needs administrator access to reset system permissions of the selected apps."
            let runner = adminRunner
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    try runner.run(script: script, prompt: prompt)
                }.value
                let okIndexes = Set(output.split(whereSeparator: \.isNewline).compactMap { line -> Int? in
                    line.hasPrefix("MCOK ") ? Int(line.dropFirst(5)) : nil
                })
                for (index, job) in rootJobs.enumerated() {
                    let path = "\(job.grant.service) \(job.grant.client)"
                    if okIndexes.contains(index) {
                        await logger.log(action: "RESET_PERMISSION", path: path, reason: "as administrator")
                        done.append(job.grant.id)
                    } else {
                        await logger.log(action: "FAILED", path: path, reason: "tccutil failed")
                        failures.append(StartupActionFailure(name: job.grant.client, path: path, reason: Self.staleAppReason))
                    }
                }
            } catch {
                for job in rootJobs {
                    failures.append(StartupActionFailure(name: job.grant.client, path: "\(job.grant.service) \(job.grant.client)", reason: error.localizedDescription))
                }
            }
        }

        // Duplicates of a pair that failed did not reset either.
        let failedClients = Set(failures.map(\.path))
        done.removeAll { id in grants.first { $0.id == id }.map { failedClients.contains("\($0.service) \($0.client)") } ?? false }

        try await logger.logSummary("Reset \(done.count) permission(s), \(failures.count) failed")
        return StartupRemovalReport(removedIDs: done, failures: failures, logFileURL: logger.logFileURL)
    }

    static let staleAppReason = "The app is no longer installed, so macOS cannot reset this entry. Remove it in System Settings → Privacy & Security."

    /// tccutil looks the bundle ID up in Launch Services; a removed app is "No such bundle identifier" (-10814).
    static func friendlyReason(_ message: String, status: Int32) -> String {
        if message.localizedCaseInsensitiveContains("No such bundle identifier") { return staleAppReason }
        return message.isEmpty ? "tccutil exit \(status)" : message
    }

    static func isValidBundleID(_ value: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_")
        return !value.isEmpty && value.count <= 255 && !value.hasPrefix("-") && !value.hasPrefix(".")
            && value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
