import Foundation
import MacCleanerShared

/// Runs one command-line tool. A protocol so tests never run the real tools.
public protocol CommandRunning: Sendable {
    func run(_ argv: [String]) -> LaunchctlResult
}

public struct LiveCommandRunner: CommandRunning {
    public init() {}

    public func run(_ argv: [String]) -> LaunchctlResult {
        guard let executable = argv.first else { return LaunchctlResult(status: -1, error: "Empty command.") }
        do {
            let output = try ProcessRunner.run(executable, arguments: Array(argv.dropFirst()))
            return LaunchctlResult(status: output.status, output: output.standardOutputText, error: output.standardErrorText)
        } catch {
            return LaunchctlResult(status: -1, error: error.localizedDescription)
        }
    }
}

public enum MaintenanceTaskID: String, Sendable, CaseIterable, Identifiable {
    case flushDNS
    case freeMemory
    case rebuildLaunchServices
    case resetQuickLook
    case resetFontCache
    case thinLocalSnapshots
    case verifyStartupDisk
    case reindexSpotlight

    public var id: String { rawValue }
}

/// A fixed maintenance job. Commands are constants; nothing user-supplied reaches a shell.
public struct MaintenanceTask: Sendable, Identifiable, Hashable {
    public var id: MaintenanceTaskID { taskID }
    public let taskID: MaintenanceTaskID
    public let title: String
    public let explanation: String
    public let systemImage: String
    /// Runs as root after one administrator password prompt for the whole batch.
    public let needsAdmin: Bool
    /// Checked by default.
    public let isRecommended: Bool
    /// Run in order; the task stops at the first failing command.
    public let commands: [[String]]

    static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    public static let all: [MaintenanceTask] = [
        MaintenanceTask(
            taskID: .flushDNS,
            title: "Flush DNS Cache",
            explanation: "Clears cached domain lookups. Helps when websites fail to load after a network or DNS change.",
            systemImage: "network",
            needsAdmin: true,
            isRecommended: true,
            commands: [["/usr/bin/dscacheutil", "-flushcache"], ["/usr/bin/killall", "-HUP", "mDNSResponder"]]
        ),
        MaintenanceTask(
            taskID: .freeMemory,
            title: "Free Up RAM",
            explanation: "Writes cached files back and frees inactive memory. The Mac may feel slower for a moment while caches refill.",
            systemImage: "memorychip",
            needsAdmin: true,
            isRecommended: true,
            commands: [["/usr/sbin/purge"]]
        ),
        MaintenanceTask(
            taskID: .rebuildLaunchServices,
            title: "Rebuild Launch Services",
            explanation: "Re-registers apps so \"Open With\" menus lose duplicates and files open in the right app.",
            systemImage: "arrow.up.forward.app",
            needsAdmin: false,
            isRecommended: true,
            commands: [[lsregister, "-r", "-f", "-all", "local,system,user"], [lsregister, "-gc"]]
        ),
        MaintenanceTask(
            taskID: .resetQuickLook,
            title: "Reset Quick Look",
            explanation: "Clears Quick Look previews and thumbnails and reloads its plug-ins. Fixes blank or wrong previews.",
            systemImage: "eye",
            needsAdmin: false,
            isRecommended: true,
            commands: [["/usr/bin/qlmanage", "-r", "cache"], ["/usr/bin/qlmanage", "-r"]]
        ),
        MaintenanceTask(
            taskID: .resetFontCache,
            title: "Reset Font Caches",
            explanation: "Removes your font caches. Fixes garbled or missing fonts. Restart or log out afterwards.",
            systemImage: "textformat",
            needsAdmin: false,
            isRecommended: false,
            commands: [["/usr/bin/atsutil", "databases", "-removeUser"]]
        ),
        MaintenanceTask(
            taskID: .thinLocalSnapshots,
            title: "Thin Time Machine Snapshots",
            explanation: "Asks macOS to delete local Time Machine snapshots on the startup disk to free space. Backups on your backup disk are not touched.",
            systemImage: "clock.arrow.circlepath",
            needsAdmin: true,
            isRecommended: false,
            commands: [["/usr/bin/tmutil", "thinlocalsnapshots", "/", "999999999999", "4"]]
        ),
        MaintenanceTask(
            taskID: .verifyStartupDisk,
            title: "Verify Startup Disk",
            explanation: "Checks the startup volume for file system errors. Read-only; to repair, use Disk Utility in macOS Recovery.",
            systemImage: "internaldrive",
            needsAdmin: false,
            isRecommended: false,
            commands: [["/usr/sbin/diskutil", "verifyVolume", "/"]]
        ),
        MaintenanceTask(
            taskID: .reindexSpotlight,
            title: "Reindex Spotlight",
            explanation: "Erases and rebuilds the Spotlight index of the startup disk. Fixes missing search results; indexing can take an hour and uses CPU meanwhile.",
            systemImage: "magnifyingglass",
            needsAdmin: true,
            isRecommended: false,
            commands: [["/usr/bin/mdutil", "-E", "/"]]
        )
    ]

    public static func task(_ id: MaintenanceTaskID) -> MaintenanceTask {
        all.first { $0.taskID == id }!
    }
}

public struct MaintenanceResult: Sendable, Identifiable, Equatable {
    public var id: MaintenanceTaskID { taskID }
    public let taskID: MaintenanceTaskID
    public let succeeded: Bool
    /// The last lines the tools printed, for the result list.
    public let output: String
    public let isDryRun: Bool

    public init(taskID: MaintenanceTaskID, succeeded: Bool, output: String, isDryRun: Bool) {
        self.taskID = taskID
        self.succeeded = succeeded
        self.output = output
        self.isDryRun = isDryRun
    }
}

public actor MaintenanceRunner {
    private let commandRunner: any CommandRunning
    private let adminRunner: any AdministratorScriptRunning

    public init(commandRunner: any CommandRunning = LiveCommandRunner(), adminRunner: any AdministratorScriptRunning = LiveAdministratorScriptRunner()) {
        self.commandRunner = commandRunner
        self.adminRunner = adminRunner
    }

    /// Runs the tasks in catalog order. Administrator tasks share one password prompt.
    public func run(
        _ ids: Set<MaintenanceTaskID>,
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil
    ) async throws -> [MaintenanceResult] {
        let logger = try ActionLogger(operationName: "Maintenance", isDryRun: dryRun, logsDirectory: logsDirectory)
        let tasks = MaintenanceTask.all.filter { ids.contains($0.taskID) }
        var results: [MaintenanceTaskID: MaintenanceResult] = [:]

        if dryRun {
            for task in tasks {
                let commandText = task.commands.map { $0.joined(separator: " ") }.joined(separator: "; ")
                await logger.log(action: "MAINTENANCE", path: task.taskID.rawValue, reason: "Dry run: would run \(commandText)\(task.needsAdmin ? " as administrator" : "")")
                results[task.taskID] = MaintenanceResult(taskID: task.taskID, succeeded: true, output: commandText, isDryRun: true)
            }
            try await logger.logSummary("Dry run, \(tasks.count) task(s)")
            return tasks.compactMap { results[$0.taskID] }
        }

        let adminTasks = tasks.filter(\.needsAdmin)
        if !adminTasks.isEmpty {
            let script = Self.adminScript(for: adminTasks)
            let names = adminTasks.map(\.title).joined(separator: ", ")
            let prompt = "Mac Cleaner needs administrator access to run: \(names)."
            let runner = adminRunner
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    try runner.run(script: script, prompt: prompt)
                }.value
                let parsed = Self.parseAdminOutput(output, count: adminTasks.count)
                for (index, task) in adminTasks.enumerated() {
                    let entry = parsed[index] ?? (succeeded: false, output: "No result.")
                    results[task.taskID] = MaintenanceResult(taskID: task.taskID, succeeded: entry.succeeded, output: entry.output, isDryRun: false)
                }
            } catch {
                for task in adminTasks {
                    results[task.taskID] = MaintenanceResult(taskID: task.taskID, succeeded: false, output: error.localizedDescription, isDryRun: false)
                }
            }
        }

        for task in tasks where !task.needsAdmin {
            let runner = commandRunner
            let commands = task.commands
            let outcome = await Task.detached(priority: .userInitiated) { () -> (Bool, String) in
                var lines: [String] = []
                for argv in commands {
                    let result = runner.run(argv)
                    let text = [result.output, result.error].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { lines.append(text) }
                    if result.status != 0 {
                        lines.append("\((argv.first! as NSString).lastPathComponent) exited with status \(result.status).")
                        return (false, lines.joined(separator: "\n"))
                    }
                }
                return (true, lines.joined(separator: "\n"))
            }.value
            results[task.taskID] = MaintenanceResult(taskID: task.taskID, succeeded: outcome.0, output: Self.tail(outcome.1), isDryRun: false)
        }

        for task in tasks {
            guard let result = results[task.taskID] else { continue }
            await logger.log(action: result.succeeded ? "MAINTENANCE" : "FAILED", path: task.taskID.rawValue, reason: result.output.isEmpty ? nil : result.output.replacingOccurrences(of: "\n", with: " | "))
        }
        try await logger.logSummary("\(results.values.filter(\.succeeded).count) of \(tasks.count) task(s) succeeded")
        return tasks.compactMap { results[$0.taskID] }
    }

    /// One root script; each task reports `MCRES <index> <status>` and its output as `MCOUT <index> <line>`.
    static func adminScript(for tasks: [MaintenanceTask]) -> String {
        tasks.enumerated().map { index, task in
            let chain = task.commands
                .map { argv in argv.map(PrivilegedScriptBuilder.shellQuote).joined(separator: " ") }
                .joined(separator: " && ")
            return """
            out=$( { \(chain) ; } 2>&1 ); rc=$?
            printf '%s\\n' "$out" | tail -n 8 | sed 's/^/MCOUT \(index) /'
            echo "MCRES \(index) $rc"
            """
        }.joined(separator: "\n")
    }

    static func parseAdminOutput(_ output: String, count: Int) -> [Int: (succeeded: Bool, output: String)] {
        var lines: [Int: [String]] = [:]
        var status: [Int: Int] = [:]
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.hasPrefix("MCOUT ") {
                let rest = line.dropFirst(6)
                guard let space = rest.firstIndex(of: " "), let index = Int(rest[..<space]) else {
                    if let index = Int(rest) { lines[index, default: []].append("") }
                    continue
                }
                lines[index, default: []].append(String(rest[rest.index(after: space)...]))
            } else if line.hasPrefix("MCRES ") {
                let parts = line.split(separator: " ")
                if parts.count == 3, let index = Int(parts[1]), let code = Int(parts[2]) {
                    status[index] = code
                }
            }
        }
        var result: [Int: (Bool, String)] = [:]
        for index in 0..<count {
            guard let code = status[index] else { continue }
            let text = (lines[index] ?? []).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            result[index] = (code == 0, code == 0 ? text : [text, "Exited with status \(code)."].filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        return result
    }

    static func tail(_ text: String, lines: Int = 8) -> String {
        text.split(whereSeparator: \.isNewline).suffix(lines).joined(separator: "\n")
    }
}
