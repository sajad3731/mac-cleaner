import Foundation
@testable import MacCleanerCore
import MacCleanerShared
import SQLite3
import Testing

private func makeHome(_ label: String) throws -> URL {
    let url = URL(filePath: "/private/tmp").appendingPathComponent("MacCleaner\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func touch(_ home: URL, _ relative: String, bytes: Int = 64) throws {
    let url = home.appendingPathComponent(relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 7, count: bytes).write(to: url)
}

private func exists(_ home: URL, _ relative: String) -> Bool {
    FileManager.default.fileExists(atPath: home.appendingPathComponent(relative).path)
}

private final class StubTCCUtil: TCCUtilRunning, @unchecked Sendable {
    var calls: [[String]] = []
    var failing: Set<String> = []
    func reset(service: String, bundleID: String) -> LaunchctlResult {
        calls.append([service, bundleID])
        return failing.contains(bundleID) ? LaunchctlResult(status: 1, error: "No such bundle identifier") : LaunchctlResult(status: 0)
    }
}

private final class ScriptRecorder: AdministratorScriptRunning, @unchecked Sendable {
    var scripts: [String] = []
    var output = ""
    func run(script: String, prompt: String) throws -> String {
        scripts.append(script)
        return output
    }
}

@Suite("Privacy items")
struct PrivacyItemsTests {
    private let chromeDefault = "Library/Application Support/Google/Chrome/Default"
    private let chromeProfile = "Library/Application Support/Google/Chrome/Profile 1"
    private let firefoxProfile = "Library/Application Support/Firefox/Profiles/abc.default-release"
    private let shared = "Library/Application Support/com.apple.sharedfilelist"

    private func makeFixture() throws -> URL {
        let home = try makeHome("Privacy")
        for file in ["History", "History-journal", "Top Sites", "Cookies", "Bookmarks", "Login Data"] {
            try touch(home, "\(chromeDefault)/\(file)")
        }
        try touch(home, "\(chromeProfile)/History")
        try touch(home, "\(chromeProfile)/Network/Cookies")
        for file in ["cookies.sqlite", "formhistory.sqlite", "places.sqlite", "logins.json"] {
            try touch(home, "\(firefoxProfile)/\(file)")
        }
        try touch(home, "Library/Safari/History.db")
        try touch(home, "Library/Safari/Bookmarks.plist")
        try touch(home, "\(shared)/com.apple.LSSharedFileList.RecentDocuments.sfl4")
        try touch(home, "\(shared)/com.apple.LSSharedFileList.FavoriteItems.sfl4")
        try touch(home, "\(shared)/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.apple.textedit.sfl4")
        try touch(home, "Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2")
        return home
    }

    @Test func pathPolicyExemptsOnlySafariHistoryFiles() throws {
        let home = try makeHome("PrivacyPolicy")
        defer { try? FileManager.default.removeItem(at: home) }
        let policy = PathPolicy(homeDirectory: home.path)
        let roots = PrivacyCatalog.allowedRoots(home: home.path)
        let history = "\(home.path)/Library/Safari/History.db"
        #expect(throws: Never.self) { try policy.validate(path: history, context: .privacyData(allowedRoots: roots)) }
        #expect(throws: PathValidationError.self) {
            try policy.validate(path: "\(home.path)/Library/Safari/Bookmarks.plist", context: .privacyData(allowedRoots: roots))
        }
        #expect(throws: PathValidationError.self) {
            try policy.validate(path: history, context: .cleanupOrLeftover(allowedRoots: roots))
        }
        #expect(throws: PathValidationError.self) {
            try policy.validate(path: "\(home.path)/Library/Keychains/login.keychain-db", context: .privacyData(allowedRoots: roots + ["\(home.path)/Library"]))
        }
    }

    @Test func scannerFindsTracesButNeverBookmarksOrPasswords() throws {
        let home = try makeFixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let sources = PrivacyScanner.scan(homeDirectory: home.path, runningBundleIDs: ["org.mozilla.firefox"])
        let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        #expect(Set(byID.keys) == ["safari", "chrome", "firefox", "macos"])

        let allPaths = sources.flatMap(\.items).flatMap(\.paths)
        for forbidden in ["Bookmarks", "Login Data", "places.sqlite", "logins.json", "Bookmarks.plist", "FavoriteItems"] {
            #expect(!allPaths.contains { $0.contains(forbidden) }, "\(forbidden) must never be listed")
        }

        let chrome = try #require(byID["chrome"])
        let chromeHistory = try #require(chrome.items.first { $0.kind == .browsingHistory })
        #expect(chromeHistory.paths.count == 4)
        let chromeCookies = try #require(chrome.items.first { $0.kind == .cookies })
        #expect(chromeCookies.paths.count == 2)

        #expect(byID["firefox"]?.isRunning == true)
        #expect(byID["firefox"]?.items.map(\.kind).sorted { $0.rawValue < $1.rawValue } == [.cookies, .formHistory])

        let macos = try #require(byID["macos"])
        #expect(macos.items.first { $0.kind == .recentItems }?.paths.count == 2)
        #expect(macos.items.contains { $0.kind == .downloadHistory })
    }

    @Test func cleanerDeletesSelectedTracesAndSkipsRunningBrowsers() async throws {
        let home = try makeFixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let running: Set<String> = ["org.mozilla.firefox"]
        let sources = PrivacyScanner.scan(homeDirectory: home.path, runningBundleIDs: running)
        let items = sources.flatMap(\.items)
        let restarts = RestartCounter()

        let dry = try await PrivacyCleaner().clean(
            items: items, sources: sources, runningBundleIDs: running, homeDirectory: home.path,
            dryRun: true, logsDirectory: home.appendingPathComponent("logs"), restartSharedFileList: { restarts.hit() }
        )
        #expect(dry.isDryRun)
        #expect(exists(home, "\(chromeDefault)/History"))
        #expect(restarts.count == 0)

        let live = try await PrivacyCleaner().clean(
            items: items, sources: sources, runningBundleIDs: running, homeDirectory: home.path,
            dryRun: false, logsDirectory: home.appendingPathComponent("logs"), restartSharedFileList: { restarts.hit() }
        )
        #expect(!exists(home, "\(chromeDefault)/History"))
        #expect(!exists(home, "\(chromeProfile)/Network/Cookies"))
        #expect(!exists(home, "Library/Safari/History.db"))
        #expect(!exists(home, "\(shared)/com.apple.LSSharedFileList.RecentDocuments.sfl4"))
        #expect(!exists(home, "Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2"))
        // Kept: bookmarks, passwords, favorites, and everything of the running browser.
        for kept in ["\(chromeDefault)/Bookmarks", "\(chromeDefault)/Login Data", "Library/Safari/Bookmarks.plist",
                     "\(shared)/com.apple.LSSharedFileList.FavoriteItems.sfl4", "\(firefoxProfile)/cookies.sqlite",
                     "\(firefoxProfile)/places.sqlite"] {
            #expect(exists(home, kept), "\(kept) must stay")
        }
        #expect(live.skipped.count == 2)
        #expect(restarts.count == 1)
    }
}

private final class RestartCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func hit() { lock.lock(); value += 1; lock.unlock() }
}

@Suite("App permissions")
struct AppPermissionsTests {
    private func makeDatabase(at path: String, rows: [(String, String, Int, Int, String?)]) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw PermissionReadError.unreadable("open") }
        defer { sqlite3_close(db) }
        let create = "CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, auth_reason INTEGER, indirect_object_identifier TEXT DEFAULT 'UNUSED', last_modified INTEGER)"
        guard sqlite3_exec(db, create, nil, nil, nil) == SQLITE_OK else { throw PermissionReadError.unreadable("create") }
        for (service, client, type, value, target) in rows {
            let sql = "INSERT INTO access VALUES ('\(service)', '\(client)', \(type), \(value), 0, '\(target ?? "UNUSED")', 1760000000)"
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw PermissionReadError.unreadable("insert") }
        }
    }

    @Test func readsBothDatabasesAndFiltersInternalEntries() throws {
        let dir = try makeHome("TCC")
        defer { try? FileManager.default.removeItem(at: dir) }
        let user = dir.appendingPathComponent("user.db").path
        let system = dir.appendingPathComponent("system.db").path
        try makeDatabase(at: user, rows: [
            ("kTCCServiceCamera", "us.zoom.xos", 0, 2, nil),
            ("kTCCServiceAppleEvents", "com.example.Script", 0, 0, "com.apple.finder"),
            ("kTCCServiceLiverpool", "com.example.hidden", 0, 2, nil),
            ("kTCCServiceMicrophone", "com.apple.Safari", 0, 2, nil),
            ("kTCCServiceMicrophone", "com.sajad.MacCleaner", 0, 2, nil)
        ])
        try makeDatabase(at: system, rows: [
            ("kTCCServiceSystemPolicyAllFiles", "/usr/local/bin/tool", 1, 2, nil),
            ("kTCCServiceScreenCapture", "com.example.Recorder", 0, 2, nil)
        ])

        let grants = try PermissionsReader.readAll(userDatabase: user, systemDatabase: system)
        #expect(Set(grants.map(\.client)) == ["us.zoom.xos", "com.example.Script", "/usr/local/bin/tool", "com.example.Recorder"])

        let automation = try #require(grants.first { $0.service == "kTCCServiceAppleEvents" })
        #expect(automation.access == .denied && automation.target == "com.apple.finder" && automation.database == .user)
        let tool = try #require(grants.first { $0.clientIsPath })
        #expect(tool.database == .system && !tool.canReset)
        #expect(grants.first { $0.client == "us.zoom.xos" }?.canReset == true)
        #expect(PermissionServiceInfo.forService("kTCCServiceCamera").title == "Camera")
        #expect(PermissionServiceInfo.forService("kTCCServiceNewThing").title == "NewThing")
    }

    @Test func missingDatabasesAreReported() {
        #expect(throws: PermissionReadError.self) {
            try PermissionsReader.readAll(userDatabase: "/private/tmp/nope-\(UUID()).db", systemDatabase: "/private/tmp/nope2-\(UUID()).db")
        }
    }

    @Test func resetUsesTccutilForUserAndOneAdminScriptForSystem() async throws {
        let logs = try makeHome("TCCLogs")
        defer { try? FileManager.default.removeItem(at: logs) }
        let tccutil = StubTCCUtil()
        tccutil.failing = ["com.example.Gone"]
        let admin = ScriptRecorder()
        admin.output = "MCOK 0\n"
        let service = PermissionResetService(tccutil: tccutil, adminRunner: admin)

        func grant(_ service: String, _ client: String, _ db: PermissionGrant.Database, path: Bool = false, target: String? = nil) -> PermissionGrant {
            PermissionGrant(service: service, client: client, clientIsPath: path, access: .allowed, target: target, lastModified: nil, database: db)
        }
        let grants = [
            grant("kTCCServiceCamera", "us.zoom.xos", .user),
            grant("kTCCServiceAppleEvents", "com.example.Script", .user, target: "com.apple.finder"),
            grant("kTCCServiceAppleEvents", "com.example.Script", .user, target: "com.apple.mail"),
            grant("kTCCServiceCamera", "com.example.Gone", .user),
            grant("kTCCServiceScreenCapture", "com.example.Recorder", .system),
            grant("kTCCServiceSystemPolicyAllFiles", "/usr/local/bin/tool", .system, path: true)
        ]

        let dry = try await service.reset(grants, dryRun: true, logsDirectory: logs)
        #expect(tccutil.calls.isEmpty && admin.scripts.isEmpty)
        #expect(dry.failures.count == 1)

        let report = try await service.reset(grants, dryRun: false, logsDirectory: logs)
        #expect(tccutil.calls == [["Camera", "us.zoom.xos"], ["AppleEvents", "com.example.Script"], ["Camera", "com.example.Gone"]])
        let script = try #require(admin.scripts.first)
        #expect(admin.scripts.count == 1)
        #expect(script.contains("/usr/bin/tccutil reset 'ScreenCapture' 'com.example.Recorder'"))
        #expect(Set(report.removedIDs) == Set([grants[0], grants[1], grants[2], grants[4]].map(\.id)))
        #expect(Set(report.failures.map(\.name)) == ["com.example.Gone", "/usr/local/bin/tool"])
    }

    @Test func rejectsUnsafeIdentifiers() {
        #expect(PermissionResetService.isValidBundleID("com.example.App-1"))
        #expect(!PermissionResetService.isValidBundleID("com.x'; rm -rf /"))
        #expect(!PermissionResetService.isValidBundleID("-flag"))
        #expect(PermissionServiceInfo.tccutilName(for: "kTCCServiceCamera") == "Camera")
        #expect(PermissionServiceInfo.tccutilName(for: "kTCCService$(id)") == nil)
    }
}
