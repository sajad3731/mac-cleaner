import Darwin
import Foundation
import MacCleanerShared

/// One root-level step of an uninstall. All steps of a run go out in a single batch,
/// so the user authorizes once.
public enum PrivilegedOperation: Sendable, Equatable {
    /// `launchctl bootout system/<label>` for a LaunchDaemon (only if it is loaded).
    case bootoutDaemon(plistPath: String, label: String?)
    /// SIGTERM, then SIGKILL, a root-owned process, but only while its executable is still under `executableRoot`.
    case terminateProcess(pid: pid_t, executableRoot: String)
    /// Rename `source` to `destination` inside the user's Trash and give it to the user.
    case moveToTrash(source: String, destination: String)
    case forgetPackage(id: String)
}

public struct PrivilegedOperationResult: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case done
        /// Nothing to do: the item was already gone, or the job/process was not running.
        case notNeeded(String)
        case failed(String)
    }

    public let status: Status

    public init(status: Status) {
        self.status = status
    }

    public var isSuccess: Bool {
        if case .failed = status { return false }
        return true
    }
}

public enum PrivilegedExecutionError: Error, LocalizedError, Equatable {
    case cancelled
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Administrator authorization was cancelled."
        case .failed(let message):
            return message
        }
    }
}

public protocol PrivilegedExecuting: Sendable {
    /// Runs every operation with one authorization. Returns one result per operation, in order.
    /// Throws only when nothing ran (for example the user cancelled the password prompt).
    func execute(
        _ operations: [PrivilegedOperation],
        validator: PrivilegedOperationValidator,
        prompt: String
    ) async throws -> [PrivilegedOperationResult]
}

// MARK: - Validation

public enum PrivilegedOperationValidationError: Error, LocalizedError, Equatable {
    case invalidDestination(String)
    case invalidLabel(String)
    case invalidProcess(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDestination(let detail): return "Invalid Trash destination: \(detail)"
        case .invalidLabel(let detail): return "Invalid launchd label: \(detail)"
        case .invalidProcess(let detail): return "Invalid process: \(detail)"
        }
    }
}

/// Re-validates every privileged operation right before it is handed to a root shell or the helper.
/// Never trusts the caller's earlier checks.
public struct PrivilegedOperationValidator: Sendable {
    public let policy: PathPolicy
    public let applicationRoots: [String]
    public let leftoverRoots: [String]
    public let trashDirectory: String
    public let trashOwnerUID: UInt32
    public let trashOwnerGID: UInt32
    public let launchDaemonsRoot: String

    public init(
        homeDirectory: String,
        applicationRoots: [String],
        leftoverRoots: [String],
        trashOwnerUID: UInt32 = getuid(),
        trashOwnerGID: UInt32 = getgid(),
        launchDaemonsRoot: String = "/Library/LaunchDaemons"
    ) {
        self.policy = PathPolicy(homeDirectory: homeDirectory)
        self.applicationRoots = applicationRoots.map(PathPolicy.cleanLexicalPath)
        self.leftoverRoots = leftoverRoots.map(PathPolicy.cleanLexicalPath)
        self.trashDirectory = PathPolicy.cleanLexicalPath("\(homeDirectory)/.Trash")
        self.trashOwnerUID = trashOwnerUID
        self.trashOwnerGID = trashOwnerGID
        self.launchDaemonsRoot = PathPolicy.cleanLexicalPath(launchDaemonsRoot)
    }

    /// Validates a file or bundle that may be moved to the Trash.
    @discardableResult
    public func validateRemovable(path: String) throws -> String {
        if path.lowercased().hasSuffix(".app") {
            return try policy.validate(
                path: path,
                context: .applicationBundle(allowedRoots: applicationRoots + leftoverRoots)
            )
        }
        return try policy.validate(
            path: path,
            context: .cleanupOrLeftover(allowedRoots: leftoverRoots + applicationRoots)
        )
    }

    public func validate(_ operation: PrivilegedOperation) throws -> PrivilegedOperation {
        switch operation {
        case .bootoutDaemon(let plistPath, let label):
            let valid = try HelperOperationValidator(launchDaemonsRoot: launchDaemonsRoot)
                .validateBootoutLaunchDaemon(plistPath: plistPath)
            if let label {
                try Self.validateLabel(label)
            }
            return .bootoutDaemon(plistPath: valid, label: label)

        case .terminateProcess(let pid, let root):
            guard pid > 1, pid != getpid() else {
                throw PrivilegedOperationValidationError.invalidProcess("PID \(pid) cannot be stopped.")
            }
            let validRoot = try validateRemovable(path: root)
            return .terminateProcess(pid: pid, executableRoot: validRoot)

        case .moveToTrash(let source, let destination):
            let validSource = try validateRemovable(path: source)
            let cleanDestination = PathPolicy.cleanLexicalPath(destination)
            let parent = (cleanDestination as NSString).deletingLastPathComponent
            let name = (cleanDestination as NSString).lastPathComponent
            guard parent == trashDirectory, !name.isEmpty, name != ".", name != "..",
                  !destination.utf8.contains(0) else {
                throw PrivilegedOperationValidationError.invalidDestination(destination)
            }
            return .moveToTrash(source: validSource, destination: cleanDestination)

        case .forgetPackage(let id):
            return .forgetPackage(id: try HelperOperationValidator().validatePackageReceiptID(id))
        }
    }

    static func validateLabel(_ label: String) throws {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard !label.isEmpty, label.count <= 256, !label.hasPrefix("-"),
              label.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw PrivilegedOperationValidationError.invalidLabel(label)
        }
    }
}

// MARK: - Shell script for the administrator-authorization path

/// Builds the `/bin/sh` script run once as root, and parses its per-step results.
/// Every value is single-quoted; operations run in a fixed order: stop launch daemons,
/// stop processes, move items, forget receipts.
public enum PrivilegedScriptBuilder {
    static let resultTag = "MCOP"

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `chown -R` for a tree in the user's own Trash. Contents before their folder (`-d`), so root-owned
    /// folders stay closed to the user until they are done. Hard-linked files keep their owner:
    /// the other name can be a system file. `quotedPath` must already be shell-quoted.
    static func changeOwnerCommand(uid: UInt32, gid: UInt32, path quotedPath: String) -> String {
        "/usr/bin/find -d -x \(quotedPath) \\( -type d -o -links 1 \\) -exec /usr/sbin/chown -h \(uid):\(gid) {} +"
    }

    /// - Parameter operations: operations already validated, with their index in the caller's list.
    public static func build(
        operations: [(index: Int, operation: PrivilegedOperation)],
        trashDirectory: String,
        uid: UInt32,
        gid: UInt32
    ) -> String {
        var lines: [String] = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "export PATH",
            "r() { printf '\(resultTag)\\t%s\\t%s\\t%s\\n' \"$1\" \"$2\" \"$(printf '%s' \"$3\" | /usr/bin/tr '\\t\\n\\r' '   ')\"; }",
            "T=\(shellQuote(trashDirectory))",
            "if [ ! -e \"$T\" ] && [ ! -L \"$T\" ]; then /bin/mkdir -m 700 \"$T\" && /usr/sbin/chown \(uid):\(gid) \"$T\"; fi",
            "trash_ok=1",
            "if [ ! -d \"$T\" ] || [ -L \"$T\" ] || [ \"$(/usr/bin/stat -f %u \"$T\")\" != \"\(uid)\" ]; then trash_ok=0; fi"
        ]

        func rank(_ op: PrivilegedOperation) -> Int {
            switch op {
            case .bootoutDaemon: return 0
            case .terminateProcess: return 1
            case .moveToTrash: return 2
            case .forgetPackage: return 3
            }
        }
        let ordered = operations.enumerated().sorted { lhs, rhs in
            let l = rank(lhs.element.operation), r = rank(rhs.element.operation)
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)

        for (index, operation) in ordered {
            switch operation {
            case .bootoutDaemon(let plistPath, let label):
                let target = label.map { "system/\($0)" }
                if let target {
                    let quoted = shellQuote(target)
                    lines.append(
                        "if /bin/launchctl print \(quoted) >/dev/null 2>&1; then "
                            + "if out=$(/bin/launchctl bootout \(quoted) 2>&1); then r \(index) OK ''; else r \(index) ERR \"$out\"; fi; "
                            + "else r \(index) SKIP 'Not loaded.'; fi"
                    )
                } else {
                    let quoted = shellQuote(plistPath)
                    lines.append(
                        "if out=$(/bin/launchctl bootout system \(quoted) 2>&1); then r \(index) OK ''; "
                            + "else case \"$out\" in *\"Could not find\"*|*\"No such process\"*|*\"Input/output error\"*) r \(index) SKIP 'Not loaded.';; *) r \(index) ERR \"$out\";; esac; fi"
                    )
                }

            case .terminateProcess(let pid, let root):
                lines.append(
                    "c=$(/bin/ps -p \(pid) -o comm= 2>/dev/null); "
                        + "case \"$c\" in \(shellQuote(root))/*) "
                        + "/bin/kill -TERM \(pid) 2>/dev/null; i=0; "
                        + "while /bin/kill -0 \(pid) 2>/dev/null && [ $i -lt 30 ]; do /bin/sleep 0.1; i=$((i+1)); done; "
                        + "if /bin/kill -0 \(pid) 2>/dev/null; then /bin/kill -KILL \(pid) 2>/dev/null; fi; "
                        + "r \(index) OK '';; "
                        + "*) r \(index) SKIP 'Not running.';; esac"
                )

            case .moveToTrash(let source, let destination):
                let src = shellQuote(source)
                let dst = shellQuote(destination)
                lines.append(
                    "if [ \"$trash_ok\" != 1 ]; then r \(index) ERR 'Your Trash folder is missing or not owned by you.'; "
                        + "elif [ ! -e \(src) ] && [ ! -L \(src) ]; then r \(index) SKIP 'Item no longer exists.'; "
                        + "elif [ -e \(dst) ] || [ -L \(dst) ]; then r \(index) ERR 'An item with the same name is already in the Trash.'; "
                        + "elif out=$(/bin/mv \(src) \(dst) 2>&1); then \(changeOwnerCommand(uid: uid, gid: gid, path: dst)) 2>/dev/null; r \(index) OK ''; "
                        + "else r \(index) ERR \"$out\"; fi"
                )

            case .forgetPackage(let id):
                lines.append(
                    "if out=$(/usr/sbin/pkgutil --forget \(shellQuote(id)) 2>&1); then r \(index) OK ''; else r \(index) ERR \"$out\"; fi"
                )
            }
        }
        lines.append("exit 0")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Parses `MCOP<TAB>index<TAB>OK|SKIP|ERR<TAB>message` lines.
    public static func parse(output: String, expectedIndexes: [Int]) -> [Int: PrivilegedOperationResult] {
        var results: [Int: PrivilegedOperationResult] = [:]
        for rawLine in output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let fields = rawLine.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3, fields[0] == resultTag, let index = Int(fields[1]) else { continue }
            let message = fields.count > 3 ? fields[3].trimmingCharacters(in: .whitespaces) : ""
            switch fields[2] {
            case "OK":
                results[index] = PrivilegedOperationResult(status: .done)
            case "SKIP":
                results[index] = PrivilegedOperationResult(status: .notNeeded(message))
            default:
                results[index] = PrivilegedOperationResult(
                    status: .failed(message.isEmpty ? "The privileged step failed." : message)
                )
            }
        }
        for index in expectedIndexes where results[index] == nil {
            results[index] = PrivilegedOperationResult(status: .failed("The privileged step did not report a result."))
        }
        return results
    }
}

/// Runs the batch through `osascript … with administrator privileges`: one system password
/// prompt for the whole uninstall. Used when the privileged helper is not installed (for
/// example ad-hoc builds without a Developer ID, where `SMAppService` cannot register it).
public struct AdministratorScriptExecutor: PrivilegedExecuting {
    public init() {}

    public func execute(
        _ operations: [PrivilegedOperation],
        validator: PrivilegedOperationValidator,
        prompt: String
    ) async throws -> [PrivilegedOperationResult] {
        var results = [PrivilegedOperationResult?](repeating: nil, count: operations.count)
        var runnable: [(index: Int, operation: PrivilegedOperation)] = []
        for (index, operation) in operations.enumerated() {
            do {
                runnable.append((index, try validator.validate(operation)))
            } catch {
                results[index] = PrivilegedOperationResult(status: .failed(error.localizedDescription))
            }
        }

        if !runnable.isEmpty {
            let script = PrivilegedScriptBuilder.build(
                operations: runnable,
                trashDirectory: validator.trashDirectory,
                uid: validator.trashOwnerUID,
                gid: validator.trashOwnerGID
            )
            let output = try await Task.detached(priority: .userInitiated) {
                try Self.runWithAdministratorPrivileges(script: script, prompt: prompt)
            }.value
            let parsed = PrivilegedScriptBuilder.parse(output: output, expectedIndexes: runnable.map(\.index))
            for (index, result) in parsed {
                results[index] = result
            }
        }
        return results.map { $0 ?? PrivilegedOperationResult(status: .failed("Not run.")) }
    }

    /// The script and prompt go in as `argv`, so neither needs AppleScript string escaping.
    static func runWithAdministratorPrivileges(script: String, prompt: String) throws -> String {
        let output = try ProcessRunner.run(
            "/usr/bin/osascript",
            arguments: [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges without altering line endings",
                "-e", "end run",
                script,
                prompt
            ]
        )

        let errText = output.standardErrorText
        if output.status != 0 {
            if errText.contains("(-128)") {
                throw PrivilegedExecutionError.cancelled
            }
            throw PrivilegedExecutionError.failed(
                errText.isEmpty ? "Administrator authorization failed (osascript exit \(output.status))." : errText
            )
        }
        return output.standardOutputText
    }
}

/// Uses the installed privileged helper when every operation is one it supports
/// (no password prompt), otherwise falls back to one administrator authorization.
public struct DefaultPrivilegedExecutor: PrivilegedExecuting {
    private let helperClient: HelperClient
    private let fallback: any PrivilegedExecuting

    public init(helperClient: HelperClient, fallback: any PrivilegedExecuting = AdministratorScriptExecutor()) {
        self.helperClient = helperClient
        self.fallback = fallback
    }

    public func execute(
        _ operations: [PrivilegedOperation],
        validator: PrivilegedOperationValidator,
        prompt: String
    ) async throws -> [PrivilegedOperationResult] {
        let helperSupportsAll = operations.allSatisfy { operation in
            switch operation {
            case .bootoutDaemon, .forgetPackage:
                return true
            case .terminateProcess:
                return false
            case .moveToTrash(let source, _):
                return validator.policy.isPath(
                    source,
                    withinAnyOf: PathPolicy.systemAllowedUninstallerRoots,
                    allowExactMatch: false
                )
            }
        }
        guard helperSupportsAll, helperClient.currentStatus() == .installed else {
            return try await fallback.execute(operations, validator: validator, prompt: prompt)
        }

        var results: [PrivilegedOperationResult] = []
        for operation in operations {
            do {
                switch try validator.validate(operation) {
                case .bootoutDaemon(let plistPath, _):
                    try await helperClient.bootoutLaunchDaemon(plistPath: plistPath, dryRun: false)
                    results.append(PrivilegedOperationResult(status: .done))
                case .forgetPackage(let id):
                    try await helperClient.forgetPackageReceipt(pkgID: id, dryRun: false)
                    results.append(PrivilegedOperationResult(status: .done))
                case .moveToTrash(let source, _):
                    let items = try await helperClient.moveToUserTrash(path: source, uid: validator.trashOwnerUID, dryRun: false)
                    if let failure = items.first(where: { $0.status == .skipped }) {
                        results.append(PrivilegedOperationResult(status: .failed(failure.reason ?? "Skipped by helper.")))
                    } else {
                        results.append(PrivilegedOperationResult(status: .done))
                    }
                case .terminateProcess:
                    results.append(PrivilegedOperationResult(status: .failed("Not supported by the helper.")))
                }
            } catch {
                results.append(PrivilegedOperationResult(status: .failed(error.localizedDescription)))
            }
        }
        return results
    }
}
