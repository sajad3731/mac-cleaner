import Foundation
import MacCleanerShared

/// Reads and removes "Open at Login" items. A protocol so tests never send Apple Events.
public protocol LoginItemsProviding: Sendable {
    func list() throws -> [LoginItem]
    func remove(_ item: LoginItem) throws
}

/// Talks to System Events through `/usr/bin/osascript`. The first call makes macOS ask the user
/// to allow Mac Cleaner to control System Events (Privacy & Security → Automation).
public struct SystemEventsLoginItems: LoginItemsProviding {
    public init() {}

    static let fieldSeparator = "\u{1F}"
    static let recordSeparator = "\u{1E}"

    public func list() throws -> [LoginItem] {
        let script = """
        on run argv
          set fieldSep to item 1 of argv
          set recordSep to item 2 of argv
          set out to ""
          tell application "System Events"
            repeat with li in every login item
              set itemPath to ""
              try
                set itemPath to (path of li) as text
              end try
              set out to out & (name of li) & fieldSep & itemPath & fieldSep & ((hidden of li) as text) & recordSep
            end repeat
          end tell
          return out
        end run
        """
        let output = try Self.runAppleScript(script, arguments: [Self.fieldSeparator, Self.recordSeparator])
        return Self.parse(output)
    }

    public func remove(_ item: LoginItem) throws {
        let script: String
        let argument: String
        if item.path.isEmpty {
            script = """
            on run argv
              tell application "System Events" to delete (every login item whose name is (item 1 of argv))
            end run
            """
            argument = item.name
        } else {
            script = """
            on run argv
              tell application "System Events" to delete (every login item whose path is (item 1 of argv))
            end run
            """
            argument = item.path
        }
        _ = try Self.runAppleScript(script, arguments: [argument])
    }

    /// Values go in as `argv`, so no AppleScript string escaping is needed.
    static func runAppleScript(_ source: String, arguments: [String]) throws -> String {
        var args: [String] = []
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            args += ["-e", String(line)]
        }
        let output = try ProcessRunner.run("/usr/bin/osascript", arguments: args + arguments)
        guard output.status == 0 else {
            let message = output.standardErrorText
            // -1743: errAEEventNotPermitted. -1744: the user has not answered the consent prompt yet.
            if message.contains("-1743") || message.contains("-1744") || message.localizedCaseInsensitiveContains("Not authorized") {
                throw StartupItemError.automationDenied
            }
            throw StartupItemError.failed(message.isEmpty ? "osascript exit \(output.status)" : message)
        }
        return output.standardOutputText
    }

    public static func parse(_ output: String, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [LoginItem] {
        let trimmed = output.trimmingCharacters(in: .newlines)
        var seen = Set<String>()
        var items: [LoginItem] = []
        for record in trimmed.components(separatedBy: recordSeparator) where !record.isEmpty {
            let fields = record.components(separatedBy: fieldSeparator)
            guard fields.count >= 3 else { continue }
            let name = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let path = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let hidden = fields[2].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
            let item = LoginItem(
                name: name.isEmpty ? (path as NSString).lastPathComponent : name,
                path: path,
                isHidden: hidden,
                exists: path.isEmpty ? false : fileExists(path)
            )
            if seen.insert(item.id).inserted {
                items.append(item)
            }
        }
        return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

public actor LoginItemsService {
    private let provider: any LoginItemsProviding

    public init(provider: any LoginItemsProviding = SystemEventsLoginItems()) {
        self.provider = provider
    }

    /// `osascript` blocks until the user answers the Automation prompt, so it runs off the actor.
    public func list() async throws -> [LoginItem] {
        let provider = provider
        return try await Task.detached(priority: .userInitiated) { try provider.list() }.value
    }

    public func remove(
        _ items: [LoginItem],
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil
    ) async throws -> StartupRemovalReport {
        let logger = try ActionLogger(operationName: "Remove Login Items", isDryRun: dryRun, logsDirectory: logsDirectory)
        var removed: [String] = []
        var failures: [StartupActionFailure] = []
        for (index, item) in items.enumerated() {
            let path = item.path.isEmpty ? item.name : item.path
            if dryRun {
                await logger.log(action: "REMOVE_LOGIN_ITEM", path: path, reason: "Dry run: would remove from Open at Login")
                removed.append(item.id)
                continue
            }
            do {
                let provider = provider
                try await Task.detached(priority: .userInitiated) { try provider.remove(item) }.value
                await logger.log(action: "REMOVE_LOGIN_ITEM", path: path)
                removed.append(item.id)
            } catch {
                await logger.log(action: "FAILED", path: path, reason: error.localizedDescription)
                failures.append(StartupActionFailure(name: item.name, path: path, reason: error.localizedDescription))
                if case StartupItemError.automationDenied = error {
                    // Every later item would fail the same way.
                    for rest in items.dropFirst(index + 1) {
                        failures.append(StartupActionFailure(name: rest.name, path: rest.path.isEmpty ? rest.name : rest.path, reason: error.localizedDescription))
                    }
                    break
                }
            }
        }
        try await logger.logSummary("Removed \(removed.count) login item(s), \(failures.count) failed")
        return StartupRemovalReport(removedIDs: removed, failures: failures, logFileURL: logger.logFileURL)
    }
}
