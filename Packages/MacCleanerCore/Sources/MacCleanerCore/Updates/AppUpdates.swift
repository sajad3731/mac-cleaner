import Foundation
import MacCleanerShared

/// An installed app and what the checker needs to know about it.
public struct UpdateCandidate: Sendable, Hashable {
    public let name: String
    public let path: String
    public let bundleIdentifier: String?
    /// `CFBundleShortVersionString`, shown to the user.
    public let shortVersion: String
    /// `CFBundleVersion`, what Sparkle compares against.
    public let buildVersion: String?
    /// `SUFeedURL`; only https feeds are used.
    public let sparkleFeed: URL?
    public let isAppStoreApp: Bool

    public init(name: String, path: String, bundleIdentifier: String?, shortVersion: String, buildVersion: String?, sparkleFeed: URL?, isAppStoreApp: Bool) {
        self.name = name
        self.path = path
        self.bundleIdentifier = bundleIdentifier
        self.shortVersion = shortVersion
        self.buildVersion = buildVersion
        self.sparkleFeed = sparkleFeed
        self.isAppStoreApp = isAppStoreApp
    }

    public static func from(_ app: InstalledApp) -> UpdateCandidate? {
        guard !app.isRemoved else { return nil }
        let info = Bundle(url: app.bundleURL)?.infoDictionary ?? [:]
        let feed = (info["SUFeedURL"] as? String).flatMap(URL.init(string:)).flatMap { $0.scheme?.lowercased() == "https" ? $0 : nil }
        return UpdateCandidate(
            name: app.name,
            path: app.bundleURL.path,
            bundleIdentifier: app.bundleIdentifier,
            shortVersion: (info["CFBundleShortVersionString"] as? String) ?? app.version,
            buildVersion: info["CFBundleVersion"] as? String,
            sparkleFeed: feed,
            isAppStoreApp: app.isAppStoreApp
        )
    }
}

public struct AppUpdate: Sendable, Identifiable, Hashable {
    public enum Source: Sendable, Hashable {
        /// The developer's own Sparkle feed. The app installs the update itself.
        case sparkle
        case appStore(storeURL: URL)
        case homebrew(token: String)

        public var title: String {
            switch self {
            case .sparkle: return "Developer"
            case .appStore: return "App Store"
            case .homebrew: return "Homebrew"
            }
        }
    }

    public var id: String { appPath }
    public let appName: String
    public let appPath: String
    public let installedVersion: String
    public let latestVersion: String
    public let source: Source
    public let downloadURL: URL?
    public let releaseNotesURL: URL?
    public let releaseNotes: String?
    public let releaseDate: Date?

    /// The command a Homebrew user runs to update.
    public var homebrewCommand: String? {
        if case .homebrew(let token) = source { return "brew upgrade --cask \(token)" }
        return nil
    }
}

public struct UpdateCheckFailure: Sendable, Hashable, Identifiable {
    public var id: String { "\(appName)|\(source)" }
    public let appName: String
    public let source: String
    public let reason: String
}

public struct UpdateCheckReport: Sendable, Equatable {
    public let updates: [AppUpdate]
    /// Apps that were checked and are current.
    public let upToDateCount: Int
    /// Apps with no Sparkle feed, no App Store receipt, and no Homebrew cask.
    public let uncheckedCount: Int
    public let failures: [UpdateCheckFailure]
    public let checkedAt: Date
}

/// Downloads a URL. A protocol so tests never touch the network.
public protocol HTTPFetching: Sendable {
    func get(_ url: URL) async throws -> (Data, Int)
}

public struct LiveHTTPFetcher: HTTPFetching {
    private let session: URLSession

    public init() {
        // Ephemeral: no cookies or cache, so feeds learn nothing beyond the request itself.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpAdditionalHeaders = ["User-Agent": "MacCleaner-UpdateCheck/1.0"]
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    public func get(_ url: URL) async throws -> (Data, Int) {
        let (data, response) = try await session.data(from: url)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

public actor AppUpdateChecker {
    private let fetcher: any HTTPFetching
    private let commandRunner: any CommandRunning
    private let brewPath: String?
    private let storeCountry: String
    private let osVersion: OperatingSystemVersion

    public init(
        fetcher: any HTTPFetching = LiveHTTPFetcher(),
        commandRunner: any CommandRunning = LiveCommandRunner(),
        brewPath: String? = AppUpdateChecker.defaultBrewPath(),
        storeCountry: String = (Locale.current.region?.identifier ?? "US").lowercased(),
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) {
        self.fetcher = fetcher
        self.commandRunner = commandRunner
        self.brewPath = brewPath
        self.storeCountry = storeCountry
        self.osVersion = osVersion
    }

    public static func defaultBrewPath() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Checks every candidate: Sparkle feeds and App Store lookups in parallel (6 at a time),
    /// Homebrew once for all casks. An app with an update from several sources is listed once.
    public func check(_ candidates: [UpdateCandidate], progress: (@Sendable (Int, Int) -> Void)? = nil) async -> UpdateCheckReport {
        let brew = await homebrewOutdated(candidates)
        var updates: [String: AppUpdate] = [:]
        var failures: [UpdateCheckFailure] = brew.failure.map { [$0] } ?? []
        var checked = Set<String>(brew.casksByAppPath.keys)
        for (path, update) in brew.updates { updates[path] = update }

        let online = candidates.filter { $0.isAppStoreApp || $0.sparkleFeed != nil }
        var done = 0
        await withTaskGroup(of: (UpdateCandidate, Result<AppUpdate?, Error>).self) { group in
            var iterator = online.makeIterator()
            func addNext() {
                guard let candidate = iterator.next() else { return }
                group.addTask { [self] in
                    do {
                        return (candidate, .success(try await self.checkOnline(candidate)))
                    } catch {
                        return (candidate, .failure(error))
                    }
                }
            }
            for _ in 0..<6 { addNext() }
            while let (candidate, result) = await group.next() {
                done += 1
                progress?(done, online.count)
                switch result {
                case .success(let update):
                    checked.insert(candidate.path)
                    // The developer's feed or the App Store wins over Homebrew's cask data.
                    if let update { updates[candidate.path] = update }
                case .failure(let error):
                    failures.append(UpdateCheckFailure(
                        appName: candidate.name,
                        source: candidate.isAppStoreApp ? "App Store" : "Sparkle feed",
                        reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    ))
                }
                addNext()
            }
        }

        let sorted = updates.values.sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
        let failedPaths = Set(failures.compactMap { failure in candidates.first { $0.name == failure.appName }?.path })
        return UpdateCheckReport(
            updates: sorted,
            upToDateCount: checked.subtracting(updates.keys).count,
            uncheckedCount: candidates.filter { !checked.contains($0.path) && !failedPaths.contains($0.path) }.count,
            failures: failures.sorted { $0.appName < $1.appName },
            checkedAt: Date()
        )
    }

    private func checkOnline(_ candidate: UpdateCandidate) async throws -> AppUpdate? {
        if candidate.isAppStoreApp {
            return try await checkAppStore(candidate)
        }
        if let feed = candidate.sparkleFeed {
            return try await checkSparkle(candidate, feed: feed)
        }
        return nil
    }

    // MARK: - Sparkle

    func checkSparkle(_ candidate: UpdateCandidate, feed: URL) async throws -> AppUpdate? {
        let (data, status) = try await fetcher.get(feed)
        guard (200..<300).contains(status) else { throw UpdateError.http(status) }
        let items = AppcastParser.parse(data)
        guard !items.isEmpty else { throw UpdateError.unreadableFeed }
        let eligible = items.filter { item in
            item.channel == nil && (item.minimumSystemVersion.map { Self.os(osVersion, satisfies: $0) } ?? true)
        }
        guard let latest = eligible.max(by: { VersionComparator.isOlder($0.comparableVersion, than: $1.comparableVersion) }) else {
            return nil
        }
        // Sparkle compares the feed's sparkle:version with CFBundleVersion.
        let installed = latest.version != nil ? (candidate.buildVersion ?? candidate.shortVersion) : candidate.shortVersion
        guard VersionComparator.isOlder(installed, than: latest.comparableVersion) else { return nil }
        return AppUpdate(
            appName: candidate.name,
            appPath: candidate.path,
            installedVersion: candidate.shortVersion,
            latestVersion: latest.displayVersion,
            source: .sparkle,
            downloadURL: latest.downloadURL,
            releaseNotesURL: latest.releaseNotesURL,
            releaseNotes: nil,
            releaseDate: latest.date
        )
    }

    static func os(_ os: OperatingSystemVersion, satisfies minimum: String) -> Bool {
        let current = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return !VersionComparator.isOlder(current, than: minimum)
    }

    // MARK: - App Store

    func checkAppStore(_ candidate: UpdateCandidate) async throws -> AppUpdate? {
        guard let bundleID = candidate.bundleIdentifier else { return nil }
        var countries = [storeCountry]
        if storeCountry != "us" { countries.append("us") }
        for country in countries {
            var components = URLComponents(string: "https://itunes.apple.com/lookup")!
            components.queryItems = [
                URLQueryItem(name: "bundleId", value: bundleID),
                URLQueryItem(name: "entity", value: "macSoftware"),
                URLQueryItem(name: "country", value: country)
            ]
            let (data, status) = try await fetcher.get(components.url!)
            guard (200..<300).contains(status) else { throw UpdateError.http(status) }
            guard let result = Self.parseStoreLookup(data) else { continue }
            guard VersionComparator.isOlder(candidate.shortVersion, than: result.version) else { return nil }
            return AppUpdate(
                appName: candidate.name,
                appPath: candidate.path,
                installedVersion: candidate.shortVersion,
                latestVersion: result.version,
                source: .appStore(storeURL: result.storeURL),
                downloadURL: nil,
                releaseNotesURL: nil,
                releaseNotes: result.releaseNotes,
                releaseDate: result.date
            )
        }
        return nil
    }

    struct StoreResult {
        let version: String
        let storeURL: URL
        let releaseNotes: String?
        let date: Date?
    }

    static func parseStoreLookup(_ data: Data) -> StoreResult? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]],
              let first = results.first,
              let version = first["version"] as? String else { return nil }
        // Open in the App Store app rather than the browser.
        let trackID = (first["trackId"] as? NSNumber)?.stringValue
        let storeURL = trackID.flatMap { URL(string: "macappstore://apps.apple.com/app/id\($0)") }
            ?? (first["trackViewUrl"] as? String).flatMap(URL.init(string:))
        guard let storeURL else { return nil }
        let date = (first["currentVersionReleaseDate"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        return StoreResult(version: version, storeURL: storeURL, releaseNotes: first["releaseNotes"] as? String, date: date)
    }

    // MARK: - Homebrew

    struct HomebrewResult {
        var updates: [String: AppUpdate] = [:]
        /// Every app installed by a cask, outdated or not.
        var casksByAppPath: [String: String] = [:]
        var failure: UpdateCheckFailure?
    }

    func homebrewOutdated(_ candidates: [UpdateCandidate]) async -> HomebrewResult {
        guard let brewPath else { return HomebrewResult() }
        let runner = commandRunner
        let env = ["/usr/bin/env", "HOMEBREW_NO_AUTO_UPDATE=1", "HOMEBREW_NO_ANALYTICS=1", "HOMEBREW_NO_ENV_HINTS=1", brewPath]
        let (outdatedResult, infoResult) = await Task.detached(priority: .userInitiated) { () -> (LaunchctlResult, LaunchctlResult) in
            (runner.run(env + ["outdated", "--cask", "--greedy", "--json=v2"]),
             runner.run(env + ["info", "--cask", "--installed", "--json=v2"]))
        }.value

        var result = HomebrewResult()
        guard outdatedResult.status == 0, infoResult.status == 0 else {
            let message = (outdatedResult.status != 0 ? outdatedResult : infoResult).message
            result.failure = UpdateCheckFailure(appName: "Homebrew", source: "Homebrew", reason: message.isEmpty ? "brew failed." : String(message.prefix(300)))
            return result
        }
        let appsByToken = Self.parseCaskApps(Data(infoResult.output.utf8))
        let byFileName = Dictionary(candidates.map { (($0.path as NSString).lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
        for (token, apps) in appsByToken {
            for app in apps {
                if let candidate = byFileName[app] { result.casksByAppPath[candidate.path] = token }
            }
        }
        for cask in Self.parseOutdated(Data(outdatedResult.output.utf8)) {
            for app in appsByToken[cask.token] ?? [] {
                guard let candidate = byFileName[app] else { continue }
                let latest = Self.displayCaskVersion(cask.current)
                // Apps that update themselves leave Homebrew's record behind; trust the app's own version.
                guard VersionComparator.isOlder(candidate.shortVersion, than: latest) else { continue }
                result.updates[candidate.path] = AppUpdate(
                    appName: candidate.name,
                    appPath: candidate.path,
                    installedVersion: candidate.shortVersion,
                    latestVersion: latest,
                    source: .homebrew(token: cask.token),
                    downloadURL: nil,
                    releaseNotesURL: nil,
                    releaseNotes: nil,
                    releaseDate: nil
                )
            }
        }
        return result
    }

    static func parseOutdated(_ data: Data) -> [(token: String, current: String)] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let casks = json["casks"] as? [[String: Any]] else { return [] }
        return casks.compactMap { cask in
            guard let token = cask["name"] as? String, let current = cask["current_version"] as? String,
                  (cask["pinned"] as? Bool) != true else { return nil }
            return (token, current)
        }
    }

    /// token → app bundle file names (`["iTerm.app"]`).
    static func parseCaskApps(_ data: Data) -> [String: [String]] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let casks = json["casks"] as? [[String: Any]] else { return [:] }
        var map: [String: [String]] = [:]
        for cask in casks {
            guard let token = cask["token"] as? String, let artifacts = cask["artifacts"] as? [[String: Any]] else { continue }
            let apps = artifacts.compactMap { $0["app"] as? [Any] }.flatMap { $0 }.compactMap { $0 as? String }
            if !apps.isEmpty { map[token] = apps.map { ($0 as NSString).lastPathComponent } }
        }
        return map
    }

    /// `4.100.1,247138` → `4.100.1`: the part after the comma is a build or download ID.
    static func displayCaskVersion(_ version: String) -> String {
        String(version.split(separator: ",").first ?? Substring(version))
    }
}

public enum UpdateError: Error, LocalizedError, Equatable {
    case http(Int)
    case unreadableFeed

    public var errorDescription: String? {
        switch self {
        case .http(let status): return "The server answered with HTTP \(status)."
        case .unreadableFeed: return "The update feed could not be read."
        }
    }
}

// MARK: - Appcast

public struct AppcastItem: Sendable, Equatable {
    public var title: String?
    /// `sparkle:version`: the build number.
    public var version: String?
    /// `sparkle:shortVersionString`: the marketing version.
    public var shortVersion: String?
    public var downloadURL: URL?
    public var releaseNotesURL: URL?
    public var minimumSystemVersion: String?
    public var channel: String?
    public var date: Date?

    var comparableVersion: String { version ?? shortVersion ?? "0" }
    var displayVersion: String { shortVersion ?? version ?? "?" }
}

/// Reads Sparkle appcasts (RSS with the `sparkle:` namespace).
public final class AppcastParser: NSObject, XMLParserDelegate {
    private var items: [AppcastItem] = []
    private var current: AppcastItem?
    private var text = ""

    public static func parse(_ data: Data) -> [AppcastItem] {
        let delegate = AppcastParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if elementName == "item" {
            current = AppcastItem()
        } else if elementName == "enclosure", var item = current {
            if let url = attributes["url"].flatMap(Self.webURL) { item.downloadURL = url }
            if item.version == nil { item.version = attributes["sparkle:version"] }
            if item.shortVersion == nil { item.shortVersion = attributes["sparkle:shortVersionString"] }
            current = item
        }
    }

    /// Feed links are opened with one click, so only web addresses are kept: never `file:` or an app's own scheme.
    static func webURL(_ string: String) -> URL? {
        guard let url = URL(string: string), ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    public func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { text = "" }
        guard current != nil else { return }
        switch elementName {
        case "item":
            if let item = current, item.version != nil || item.shortVersion != nil { items.append(item) }
            current = nil
        case "title": current?.title = value
        case "sparkle:version": if !value.isEmpty { current?.version = value }
        case "sparkle:shortVersionString": if !value.isEmpty { current?.shortVersion = value }
        case "sparkle:minimumSystemVersion": if !value.isEmpty { current?.minimumSystemVersion = value }
        case "sparkle:channel": if !value.isEmpty { current?.channel = value }
        case "sparkle:releaseNotesLink", "sparkle:fullReleaseNotesLink":
            if current?.releaseNotesURL == nil { current?.releaseNotesURL = Self.webURL(value) }
        case "pubDate":
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
            current?.date = formatter.date(from: value)
        default: break
        }
    }
}

// MARK: - Versions

/// Sparkle-style comparison: numbers compare as numbers, text parts as text, and a release
/// is newer than the same version with a pre-release suffix (`1.0` > `1.0b2`).
public enum VersionComparator {
    public static func isOlder(_ lhs: String, than rhs: String) -> Bool {
        compare(lhs, rhs) == .orderedAscending
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = tokens(lhs), b = tokens(rhs)
        for index in 0..<max(a.count, b.count) {
            switch (index < a.count ? a[index] : nil, index < b.count ? b[index] : nil) {
            case let (.number(x)?, .number(y)?):
                if x != y { return x < y ? .orderedAscending : .orderedDescending }
            case let (.text(x)?, .text(y)?):
                let order = x.compare(y, options: [.caseInsensitive, .numeric])
                if order != .orderedSame { return order }
            case (.number?, .text?):
                return .orderedDescending
            case (.text?, .number?):
                return .orderedAscending
            case (.number(let x)?, nil):
                return x == 0 && a[index...].allSatisfy({ $0 == .number(0) }) ? .orderedSame : .orderedDescending
            case (nil, .number(let y)?):
                return y == 0 && b[index...].allSatisfy({ $0 == .number(0) }) ? .orderedSame : .orderedAscending
            case (.text?, nil):
                return .orderedAscending
            case (nil, .text?):
                return .orderedDescending
            case (nil, nil):
                return .orderedSame
            }
        }
        return .orderedSame
    }

    enum Token: Equatable {
        case number(UInt64)
        case text(String)
    }

    static func tokens(_ version: String) -> [Token] {
        var result: [Token] = []
        var buffer = ""
        var bufferIsDigit: Bool?
        func flush() {
            guard let isDigit = bufferIsDigit, !buffer.isEmpty else { return }
            result.append(isDigit ? .number(UInt64(buffer.prefix(18)) ?? 0) : .text(buffer))
            buffer = ""
            bufferIsDigit = nil
        }
        for character in version.trimmingCharacters(in: .whitespaces) {
            if character.isASCII && (character.isLetter || character.isNumber) {
                let isDigit = character.isNumber
                if bufferIsDigit != nil && bufferIsDigit != isDigit { flush() }
                bufferIsDigit = isDigit
                buffer.append(character)
            } else {
                flush()
            }
        }
        flush()
        return result
    }
}
