import Foundation
@testable import MacCleanerCore
import Testing

private struct StubFetcher: HTTPFetching {
    let responses: [String: (String, Int)]
    func get(_ url: URL) async throws -> (Data, Int) {
        let key = responses.keys.first { url.absoluteString.hasPrefix($0) }
        guard let key, let (body, status) = responses[key] else { throw URLError(.cannotFindHost) }
        return (Data(body.utf8), status)
    }
}

private final class StubBrew: CommandRunning, @unchecked Sendable {
    var outdated = #"{"formulae":[],"casks":[{"name":"iterm2","installed_versions":["3.7.8"],"current_version":"3.7.9","pinned":false},{"name":"pinned-app","installed_versions":["1"],"current_version":"2","pinned":true}]}"#
    var info = #"{"casks":[{"token":"iterm2","artifacts":[{"app":["iTerm.app"],"target":"/Applications/iTerm.app"}]},{"token":"docker-desktop","artifacts":[{"app":["Docker.app"]}]}]}"#
    var calls: [[String]] = []
    func run(_ argv: [String]) -> LaunchctlResult {
        calls.append(argv)
        if argv.contains("outdated") { return LaunchctlResult(status: 0, output: outdated) }
        if argv.contains("info") { return LaunchctlResult(status: 0, output: info) }
        return LaunchctlResult(status: 1)
    }
}

private let appcast = """
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel>
  <item>
    <title>Version 2.1</title>
    <pubDate>Tue, 10 Nov 2026 12:00:00 +0000</pubDate>
    <sparkle:releaseNotesLink>https://example.com/notes/2.1</sparkle:releaseNotesLink>
    <enclosure url="https://example.com/App-2.1.zip" sparkle:version="210" sparkle:shortVersionString="2.1" length="1"/>
  </item>
  <item>
    <title>Beta</title>
    <sparkle:channel>beta</sparkle:channel>
    <enclosure url="https://example.com/App-3.0b1.zip" sparkle:version="300" sparkle:shortVersionString="3.0b1"/>
  </item>
  <item>
    <title>Needs a future macOS</title>
    <sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>
    <sparkle:version>400</sparkle:version>
    <sparkle:shortVersionString><![CDATA[4.0]]></sparkle:shortVersionString>
    <enclosure url="https://example.com/App-4.0.zip"/>
  </item>
  <item>
    <enclosure url="https://example.com/App-2.0.zip" sparkle:version="200" sparkle:shortVersionString="2.0"/>
  </item>
</channel>
</rss>
"""

@Suite("App Updater")
struct AppUpdaterTests {
    private func candidate(_ name: String, short: String, build: String?, feed: String? = nil, store: Bool = false, id: String? = nil) -> UpdateCandidate {
        UpdateCandidate(name: name, path: "/Applications/\(name).app", bundleIdentifier: id ?? "com.example.\(name)", shortVersion: short,
                        buildVersion: build, sparkleFeed: feed.flatMap(URL.init(string:)), isAppStoreApp: store)
    }

    @Test func comparesVersionsLikeSparkle() {
        #expect(VersionComparator.isOlder("1.9", than: "1.10"))
        #expect(VersionComparator.isOlder("2.0b2", than: "2.0"))
        #expect(VersionComparator.isOlder("2.0b2", than: "2.0b10"))
        #expect(VersionComparator.compare("1.0", "1.0.0") == .orderedSame)
        #expect(VersionComparator.isOlder("3.7.8", than: "3.7.9"))
        #expect(!VersionComparator.isOlder("10.0", than: "9.9.9"))
        #expect(VersionComparator.isOlder("1.2", than: "1.2.1"))
    }

    @Test func parsesAppcastAttributesElementsAndCDATA() {
        let items = AppcastParser.parse(Data(appcast.utf8))
        #expect(items.count == 4)
        #expect(items[0].version == "210" && items[0].shortVersion == "2.1")
        #expect(items[0].releaseNotesURL?.absoluteString == "https://example.com/notes/2.1")
        #expect(items[0].date != nil)
        #expect(items[1].channel == "beta")
        #expect(items[2].shortVersion == "4.0" && items[2].minimumSystemVersion == "99.0")
        #expect(AppcastParser.parse(Data("not xml".utf8)).isEmpty)
    }

    @Test func sparkleSkipsBetaAndUnsupportedOSAndComparesBuilds() async throws {
        let checker = AppUpdateChecker(fetcher: StubFetcher(responses: ["https://example.com/appcast": (appcast, 200)]), brewPath: nil)
        let feed = "https://example.com/appcast.xml"
        let old = try await checker.checkSparkle(candidate("Old", short: "2.0", build: "200", feed: feed), feed: URL(string: feed)!)
        #expect(old?.latestVersion == "2.1")
        #expect(old?.downloadURL?.absoluteString == "https://example.com/App-2.1.zip")
        // Same marketing version, newer build: still current.
        let current = try await checker.checkSparkle(candidate("Current", short: "2.1", build: "210", feed: feed), feed: URL(string: feed)!)
        #expect(current == nil)
    }

    @Test func appStoreLookupFallsBackToUSAndOpensTheStoreApp() async throws {
        let json = #"{"resultCount":1,"results":[{"version":"5.2","trackId":123456,"trackViewUrl":"https://apps.apple.com/app/id123456","releaseNotes":"Fixes","currentVersionReleaseDate":"2026-11-01T08:00:00Z"}]}"#
        let empty = #"{"resultCount":0,"results":[]}"#
        let fetcher = StubFetcher(responses: [
            "https://itunes.apple.com/lookup?bundleId=com.example.Notes&entity=macSoftware&country=ir": (empty, 200),
            "https://itunes.apple.com/lookup?bundleId=com.example.Notes&entity=macSoftware&country=us": (json, 200)
        ])
        let checker = AppUpdateChecker(fetcher: fetcher, brewPath: nil, storeCountry: "ir")
        let update = try await checker.checkAppStore(candidate("Notes", short: "5.1", build: nil, store: true))
        #expect(update?.latestVersion == "5.2")
        #expect(update?.source == .appStore(storeURL: URL(string: "macappstore://apps.apple.com/app/id123456")!))
        #expect(update?.releaseNotes == "Fixes")
    }

    @Test func fullCheckMergesSourcesAndReportsFailures() async throws {
        let brew = StubBrew()
        let fetcher = StubFetcher(responses: [
            "https://example.com/appcast": (appcast, 200),
            "https://broken.example.com/": ("", 500)
        ])
        let checker = AppUpdateChecker(fetcher: fetcher, commandRunner: brew, brewPath: "/usr/local/bin/brew")
        let candidates = [
            candidate("iTerm", short: "3.7.8", build: "3.7.8"),
            candidate("Docker", short: "4.100.1", build: nil),
            candidate("Sparkly", short: "2.0", build: "200", feed: "https://example.com/appcast.xml"),
            candidate("Broken", short: "1.0", build: "1", feed: "https://broken.example.com/feed.xml"),
            candidate("Plain", short: "1.0", build: "1"),
            // Updated itself past what Homebrew recorded.
            candidate("Self", short: "9.1", build: "9.1")
        ]
        brew.outdated = brew.outdated.replacingOccurrences(of: #"{"name":"pinned-app""#, with: #"{"name":"self-updater","installed_versions":["9.0"],"current_version":"9.1","pinned":false},{"name":"pinned-app""#)
        brew.info = brew.info.replacingOccurrences(of: #"{"token":"docker-desktop""#, with: #"{"token":"self-updater","artifacts":[{"app":["Self.app"]}]},{"token":"docker-desktop""#)
        let report = await checker.check(candidates)

        #expect(report.updates.map(\.appName) == ["iTerm", "Sparkly"])
        #expect(report.updates.first { $0.appName == "iTerm" }?.homebrewCommand == "brew upgrade --cask iterm2")
        #expect(report.updates.first { $0.appName == "Sparkly" }?.source == .sparkle)
        #expect(report.failures.map(\.appName) == ["Broken"])
        #expect(report.upToDateCount == 2) // Docker and Self, via their casks
        #expect(report.uncheckedCount == 1) // Plain
        #expect(brew.calls.allSatisfy { $0.starts(with: ["/usr/bin/env", "HOMEBREW_NO_AUTO_UPDATE=1"]) })
    }

    @Test func caskVersionsDropBuildSuffix() {
        #expect(AppUpdateChecker.displayCaskVersion("4.100.1,247138") == "4.100.1")
        #expect(AppUpdateChecker.os(OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0), satisfies: "15.0"))
        #expect(!AppUpdateChecker.os(OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0), satisfies: "26.2"))
    }
}
