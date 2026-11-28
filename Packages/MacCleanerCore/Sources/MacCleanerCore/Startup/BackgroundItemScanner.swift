import AppKit
import Darwin
import Foundation
import MacCleanerShared

/// Runs `/bin/launchctl`. A protocol so tests never touch the real launchd.
public protocol LaunchctlRunning: Sendable {
    func run(_ arguments: [String]) -> LaunchctlResult
}

public struct LaunchctlResult: Sendable, Equatable {
    public let status: Int32
    public let output: String
    public let error: String

    public init(status: Int32, output: String = "", error: String = "") {
        self.status = status
        self.output = output
        self.error = error
    }

    public var message: String {
        error.isEmpty ? output.trimmingCharacters(in: .whitespacesAndNewlines) : error
    }
}

public struct LiveLaunchctl: LaunchctlRunning {
    public init() {}

    public func run(_ arguments: [String]) -> LaunchctlResult {
        do {
            let output = try ProcessRunner.run("/bin/launchctl", arguments: arguments)
            return LaunchctlResult(status: output.status, output: output.standardOutputText, error: output.standardErrorText)
        } catch {
            return LaunchctlResult(status: -1, error: error.localizedDescription)
        }
    }
}

/// Lists third-party launchd jobs with their enabled and loaded state. Read-only.
public struct BackgroundItemScanner: Sendable {
    public struct Roots: Sendable {
        public let userAgents: String
        public let systemAgents: String
        public let daemons: String

        public init(userAgents: String, systemAgents: String, daemons: String) {
            self.userAgents = userAgents
            self.systemAgents = systemAgents
            self.daemons = daemons
        }

        public static func live(homeDirectory: String = NSHomeDirectory()) -> Roots {
            Roots(
                userAgents: "\(PathPolicy.cleanLexicalPath(homeDirectory))/Library/LaunchAgents",
                systemAgents: "/Library/LaunchAgents",
                daemons: "/Library/LaunchDaemons"
            )
        }
    }

    private let roots: Roots
    private let uid: UInt32
    private let launchctl: any LaunchctlRunning
    private let appPathForBundleID: @Sendable (String) -> String?
    private let includeAppleLabels: Bool

    public init(
        roots: Roots = .live(),
        uid: UInt32 = getuid(),
        launchctl: any LaunchctlRunning = LiveLaunchctl(),
        includeAppleLabels: Bool = false,
        appPathForBundleID: @escaping @Sendable (String) -> String? = { bundleID in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path
        }
    ) {
        self.roots = roots
        self.uid = uid
        self.launchctl = launchctl
        self.appPathForBundleID = appPathForBundleID
        self.includeAppleLabels = includeAppleLabels
    }

    public func scan() -> [BackgroundItem] {
        let userOverrides = Self.parseDisabledOverrides(launchctl.run(["print-disabled", "gui/\(uid)"]).output)
        let systemOverrides = Self.parseDisabledOverrides(launchctl.run(["print-disabled", "system"]).output)

        var items: [BackgroundItem] = []
        let sources: [(BackgroundItem.Kind, String)] = [
            (.userAgent, roots.userAgents),
            (.systemAgent, roots.systemAgents),
            (.daemon, roots.daemons)
        ]
        for (kind, directory) in sources {
            let overrides = kind == .daemon ? systemOverrides : userOverrides
            for plistPath in Self.plistFiles(in: directory) {
                if let item = makeItem(kind: kind, plistPath: plistPath, overrides: overrides) {
                    items.append(item)
                }
            }
        }
        return items.sorted { lhs, rhs in
            let order = lhs.ownerName.localizedCaseInsensitiveCompare(rhs.ownerName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.label < rhs.label
        }
    }

    private func makeItem(kind: BackgroundItem.Kind, plistPath: String, overrides: [String: Bool]) -> BackgroundItem? {
        guard let data = FileManager.default.contents(atPath: plistPath),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = dict["Label"] as? String, !label.isEmpty else {
            return nil
        }
        // Apple's own jobs are part of macOS, not something to manage here. The malware scan
        // includes them to catch jobs that only borrow an Apple name.
        if label.hasPrefix("com.apple.") && !includeAppleLabels { return nil }

        let program = LaunchdJob.read(plistPath: plistPath)?.programPath
        let disabledInPlist = dict["Disabled"] as? Bool ?? false
        let isEnabled = overrides[label].map { !$0 } ?? !disabledInPlist
        let keepsAlive: Bool
        if let flag = dict["KeepAlive"] as? Bool {
            keepsAlive = flag
        } else {
            keepsAlive = dict["KeepAlive"] is [String: Any]
        }

        let ownerApp = ownerAppPath(programPath: program, plist: dict)
        let ownerName = ownerApp.map { Self.displayName(ofApp: $0) } ?? Self.vendorName(fromLabel: label)
        let isProgramMissing = program.map { !FileManager.default.fileExists(atPath: $0) } ?? false
        let target = "\(kind == .daemon ? "system" : "gui/\(uid)")/\(label)"
        let printed = launchctl.run(["print", target])
        let isLoaded = printed.status == 0

        return BackgroundItem(
            kind: kind,
            plistPath: plistPath,
            label: label,
            programPath: program,
            ownerName: ownerName,
            ownerAppPath: ownerApp,
            runsAtLoad: dict["RunAtLoad"] as? Bool ?? false,
            keepsAlive: keepsAlive,
            isEnabled: isEnabled,
            isLoaded: isLoaded,
            isRunning: isLoaded && Self.reportsRunning(printed.output),
            isProgramMissing: isProgramMissing,
            needsAdminToRemove: SafeFileOps.requiresPrivilegeToMove(atPath: plistPath, uid: uid)
        )
    }

    private func ownerAppPath(programPath: String?, plist: [String: Any]) -> String? {
        if let programPath, let app = Self.enclosingAppBundle(of: programPath) {
            return app
        }
        var bundleIDs: [String] = []
        if let one = plist["AssociatedBundleIdentifiers"] as? String {
            bundleIDs = [one]
        } else if let many = plist["AssociatedBundleIdentifiers"] as? [String] {
            bundleIDs = many
        }
        for bundleID in bundleIDs {
            if let path = appPathForBundleID(bundleID) {
                return path
            }
        }
        return nil
    }

    // MARK: - Helpers (internal for tests)

    static func plistFiles(in directory: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return names
            .filter { $0.lowercased().hasSuffix(".plist") && !$0.hasPrefix(".") }
            .sorted()
            .map { "\(directory)/\($0)" }
            .filter { path in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            }
    }

    /// Parses `launchctl print-disabled <domain>`: `"label" => disabled` (or `true`, on older systems).
    /// Returns label → true when disabled.
    public static func parseDisabledOverrides(_ output: String) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("\""), let arrow = line.range(of: "=>") else { continue }
            let key = line[line.startIndex..<arrow.lowerBound]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let value = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            guard !key.isEmpty else { continue }
            switch value {
            case "disabled", "true": result[key] = true
            case "enabled", "false": result[key] = false
            default: continue
            }
        }
        return result
    }

    /// `launchctl print <target>` has a top-level `state = running` line while the job's process is alive.
    public static func reportsRunning(_ printOutput: String) -> Bool {
        printOutput.split(whereSeparator: \.isNewline).contains { line in
            line.trimmingCharacters(in: .whitespaces) == "state = running"
        }
    }

    /// `/Applications/Foo.app/Contents/MacOS/Helper` → `/Applications/Foo.app` (outermost bundle).
    public static func enclosingAppBundle(of path: String) -> String? {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let index = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }
        return "/" + components[...index].joined(separator: "/")
    }

    static func displayName(ofApp path: String) -> String {
        if let info = Bundle(path: path)?.infoDictionary {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = info[key] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty {
                    return name
                }
            }
        }
        return ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    private static let genericLabelParts: Set<String> = [
        "com", "org", "net", "io", "co", "app", "dev", "me", "de", "uk", "us", "local", "github", "gitlab",
        "agent", "helper", "daemon", "service", "updater", "update", "launcher", "wake", "plist", "xpc"
    ]

    /// `com.google.GoogleUpdater.wake` → `google`; `io.github.clash-verge-rev.service` → `clash-verge-rev`.
    public static func vendorName(fromLabel label: String) -> String {
        let parts = label.split(separator: ".").map(String.init)
        if let vendor = parts.first(where: { !genericLabelParts.contains($0.lowercased()) && !$0.isEmpty }) {
            return vendor.prefix(1).uppercased() + vendor.dropFirst()
        }
        return label
    }
}
