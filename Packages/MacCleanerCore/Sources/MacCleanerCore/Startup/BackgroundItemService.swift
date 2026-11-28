import Darwin
import Foundation
import MacCleanerShared

/// Runs one shell script as root after one administrator password prompt.
public protocol AdministratorScriptRunning: Sendable {
    func run(script: String, prompt: String) throws -> String
}

public struct LiveAdministratorScriptRunner: AdministratorScriptRunning {
    public init() {}

    public func run(script: String, prompt: String) throws -> String {
        try AdministratorScriptExecutor.runWithAdministratorPrivileges(script: script, prompt: prompt)
    }
}

/// Turns third-party launchd jobs on or off and moves their plists to the Trash.
///
/// Disabling writes launchd's persistent disabled override (`launchctl disable`) and boots the job
/// out, so it stays off after a restart and the app can be turned back on later. Removing boots the
/// job out and moves its plist to the Trash.
public actor BackgroundItemService {
    private let launchctl: any LaunchctlRunning
    private let adminRunner: any AdministratorScriptRunning
    private let runtime: any UninstallerRuntimeProviding
    private let privilegedExecutor: any PrivilegedExecuting
    private let homeDirectory: String
    private let uid: UInt32
    private let gid: UInt32
    private let daemonsRoot: String

    public init(
        helperClient: HelperClient = HelperClient(),
        launchctl: any LaunchctlRunning = LiveLaunchctl(),
        adminRunner: any AdministratorScriptRunning = LiveAdministratorScriptRunner(),
        runtime: any UninstallerRuntimeProviding = LiveUninstallerRuntime(),
        privilegedExecutor: (any PrivilegedExecuting)? = nil,
        homeDirectory: String = NSHomeDirectory(),
        uid: UInt32 = getuid(),
        gid: UInt32 = getgid(),
        daemonsRoot: String = "/Library/LaunchDaemons"
    ) {
        self.launchctl = launchctl
        self.adminRunner = adminRunner
        self.runtime = runtime
        self.privilegedExecutor = privilegedExecutor ?? DefaultPrivilegedExecutor(helperClient: helperClient)
        self.homeDirectory = PathPolicy.cleanLexicalPath(homeDirectory)
        self.uid = uid
        self.gid = gid
        self.daemonsRoot = PathPolicy.cleanLexicalPath(daemonsRoot)
    }

    // MARK: - Enable / disable

    public func setEnabled(
        _ item: BackgroundItem,
        enabled: Bool,
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil
    ) async throws {
        try PrivilegedOperationValidator.validateLabel(item.label)
        let logger = try ActionLogger(operationName: "Background Items", isDryRun: dryRun, logsDirectory: logsDirectory)
        let action = enabled ? "ENABLE_JOB" : "DISABLE_JOB"
        let target = item.serviceTarget(uid: uid)

        if dryRun {
            await logger.log(action: action, path: item.plistPath, reason: "Dry run: would \(enabled ? "enable" : "disable") \(target)")
            try await logger.logSummary("Dry run, nothing changed")
            return
        }

        do {
            if item.needsAdminToToggle {
                try await toggleDaemon(item, enabled: enabled)
            } else {
                try toggleUserDomainJob(item, enabled: enabled)
            }
            await logger.log(action: action, path: item.plistPath, reason: target)
            try await logger.logSummary("\(enabled ? "Enabled" : "Disabled") \(target)")
        } catch {
            await logger.log(action: "\(action)_FAILED", path: item.plistPath, reason: error.localizedDescription)
            try? await logger.logSummary("Failed")
            throw error
        }
    }

    private func toggleUserDomainJob(_ item: BackgroundItem, enabled: Bool) throws {
        let domain = item.domain(uid: uid)
        let target = item.serviceTarget(uid: uid)
        let isLoaded = launchctl.run(["print", target]).status == 0

        if enabled {
            try check(launchctl.run(["enable", target]), "enable \(item.label)")
            if !isLoaded {
                let result = launchctl.run(["bootstrap", domain, item.plistPath])
                // The override is already cleared, so the job starts at next login even if it cannot start now.
                if result.status != 0 {
                    throw StartupItemError.launchctlFailed(
                        "\(item.label) is enabled but could not start now: \(result.message) (launchctl exit \(result.status))."
                    )
                }
            }
        } else {
            try check(launchctl.run(["disable", target]), "disable \(item.label)")
            if isLoaded {
                let result = launchctl.run(["bootout", target])
                if result.status != 0, !Self.isNotLoadedMessage(result.message) {
                    throw StartupItemError.launchctlFailed(
                        "\(item.label) is disabled but is still running until next login: \(result.message)."
                    )
                }
            }
        }
    }

    private func toggleDaemon(_ item: BackgroundItem, enabled: Bool) async throws {
        let plist = try validatedDaemonPlist(item.plistPath)
        let script = Self.daemonToggleScript(label: item.label, plistPath: plist, enabled: enabled)
        let prompt = enabled
            ? "Mac Cleaner needs administrator access to turn on the background service \(item.label)."
            : "Mac Cleaner needs administrator access to turn off the background service \(item.label)."
        // The password prompt can stay open for minutes; keep it off the actor's executor.
        let runner = adminRunner
        let output = try await Task.detached(priority: .userInitiated) {
            try runner.run(script: script, prompt: prompt)
        }.value
        if let failure = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("MCFAIL ") }) {
            throw StartupItemError.launchctlFailed(String(failure.dropFirst("MCFAIL ".count)))
        }
    }

    /// Root script for a daemon. `label` must already be validated; every value is single-quoted.
    static func daemonToggleScript(label: String, plistPath: String, enabled: Bool) -> String {
        let target = PrivilegedScriptBuilder.shellQuote("system/\(label)")
        let plist = PrivilegedScriptBuilder.shellQuote(plistPath)
        if enabled {
            return """
            /bin/launchctl enable \(target) || { echo "MCFAIL could not enable \(label)"; exit 0; }
            if ! /bin/launchctl print \(target) >/dev/null 2>&1; then
              /bin/launchctl bootstrap system \(plist) 2>/dev/null || echo "MCFAIL \(label) is enabled but could not start now"
            fi
            """
        }
        return """
        /bin/launchctl disable \(target) || { echo "MCFAIL could not disable \(label)"; exit 0; }
        if /bin/launchctl print \(target) >/dev/null 2>&1; then
          /bin/launchctl bootout \(target) 2>/dev/null || echo "MCFAIL \(label) is disabled but is still running until restart"
        fi
        """
    }

    private func validatedDaemonPlist(_ path: String) throws -> String {
        let clean = PathPolicy.cleanLexicalPath(path)
        let parent = (clean as NSString).deletingLastPathComponent
        guard parent == daemonsRoot, clean.lowercased().hasSuffix(".plist"), !clean.utf8.contains(0) else {
            throw StartupItemError.invalidItem("\(path) is not a LaunchDaemon plist in \(daemonsRoot).")
        }
        // A symlinked plist must not point launchd at a file outside the daemons folder.
        let policy = PathPolicy()
        let realRoot = policy.resolveRealPathIfPossible(daemonsRoot) ?? daemonsRoot
        if let resolved = policy.resolveRealPathIfPossible(clean),
           (resolved as NSString).deletingLastPathComponent != realRoot {
            throw StartupItemError.invalidItem("\(path) resolves outside \(daemonsRoot).")
        }
        return clean
    }

    // MARK: - Remove

    /// Boots each job out and moves its plist to the Trash. Root-owned plists and daemons go in one
    /// administrator batch. One failure never blocks the other items.
    public func remove(
        _ items: [BackgroundItem],
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil
    ) async throws -> StartupRemovalReport {
        let logger = try ActionLogger(operationName: "Remove Background Items", isDryRun: dryRun, logsDirectory: logsDirectory)
        let policy = PathPolicy(homeDirectory: homeDirectory)
        let validator = PrivilegedOperationValidator(
            homeDirectory: homeDirectory,
            applicationRoots: [],
            leftoverRoots: policy.userAllowedUninstallerRoots + PathPolicy.systemAllowedUninstallerRoots,
            trashOwnerUID: uid,
            trashOwnerGID: gid,
            launchDaemonsRoot: daemonsRoot
        )

        var removed: [String] = []
        var failures: [StartupActionFailure] = []
        var privilegedOps: [PrivilegedOperation] = []
        var privilegedItems: [BackgroundItem?] = []
        var reservedTrashNames = Set<String>()

        for item in items {
            do {
                try PrivilegedOperationValidator.validateLabel(item.label)
                _ = try validator.validateRemovable(path: item.plistPath)
            } catch {
                failures.append(await Self.fail(logger, item, error.localizedDescription))
                continue
            }

            if dryRun {
                await logger.log(action: "REMOVE_JOB", path: item.plistPath, reason: "Dry run: would boot out \(item.serviceTarget(uid: uid)) and move the plist to the Trash")
                removed.append(item.plistPath)
                continue
            }

            if item.kind == .daemon {
                privilegedOps.append(.bootoutDaemon(plistPath: item.plistPath, label: item.label))
                privilegedItems.append(nil)
            } else {
                do {
                    try runtime.bootoutUserAgent(uid: uid, plistPath: item.plistPath)
                } catch {
                    await logger.log(action: "BOOTOUT_WARN", path: item.plistPath, reason: error.localizedDescription)
                }
            }

            if item.needsAdminToRemove || SafeFileOps.requiresPrivilegeToMove(atPath: item.plistPath, uid: uid) {
                let destination = UninstallerService.uniqueTrashDestination(
                    for: item.plistPath,
                    trashDirectory: validator.trashDirectory,
                    reserved: &reservedTrashNames
                )
                privilegedOps.append(.moveToTrash(source: item.plistPath, destination: destination))
                privilegedItems.append(item)
            } else {
                do {
                    _ = try await runtime.recycleToTrash(url: URL(filePath: item.plistPath))
                    await logger.log(action: "TRASHED", path: item.plistPath)
                    removed.append(item.plistPath)
                } catch {
                    failures.append(await Self.fail(logger, item, error.localizedDescription))
                }
            }
        }

        if !privilegedOps.isEmpty {
            let names = Set(items.map(\.ownerName)).sorted().joined(separator: ", ")
            let prompt = "Mac Cleaner needs administrator access to stop and remove background services of \(names)."
            let results: [PrivilegedOperationResult]
            do {
                results = try await privilegedExecutor.execute(privilegedOps, validator: validator, prompt: prompt)
            } catch {
                results = Array(repeating: PrivilegedOperationResult(status: .failed(error.localizedDescription)), count: privilegedOps.count)
            }
            for (index, operation) in privilegedOps.enumerated() {
                let result = index < results.count ? results[index] : PrivilegedOperationResult(status: .failed("No result."))
                guard case .moveToTrash(let source, _) = operation, let item = privilegedItems[index] else {
                    if case .failed(let reason) = result.status {
                        await logger.log(action: "BOOTOUT_WARN", path: operationPath(operation), reason: reason)
                    }
                    continue
                }
                switch result.status {
                case .done, .notNeeded:
                    await logger.log(action: "TRASHED", path: source, reason: "as administrator")
                    removed.append(item.plistPath)
                case .failed(let reason):
                    failures.append(await Self.fail(logger, item, reason))
                }
            }
        }

        try await logger.logSummary("Removed \(removed.count) background item(s), \(failures.count) failed")
        return StartupRemovalReport(removedIDs: removed, failures: failures, logFileURL: logger.logFileURL)
    }

    // MARK: - Helpers

    private func operationPath(_ operation: PrivilegedOperation) -> String {
        switch operation {
        case .bootoutDaemon(let path, _): return path
        case .moveToTrash(let source, _): return source
        case .terminateProcess(_, let root): return root
        case .forgetPackage(let id): return id
        }
    }

    private func check(_ result: LaunchctlResult, _ what: String) throws {
        guard result.status == 0 else {
            throw StartupItemError.launchctlFailed("Could not \(what): \(result.message) (launchctl exit \(result.status)).")
        }
    }

    static func isNotLoadedMessage(_ message: String) -> Bool {
        message.localizedCaseInsensitiveContains("Could not find service")
            || message.localizedCaseInsensitiveContains("No such process")
            || message.localizedCaseInsensitiveContains("not find")
    }

    private static func fail(_ logger: ActionLogger, _ item: BackgroundItem, _ reason: String) async -> StartupActionFailure {
        await logger.log(action: "FAILED", path: item.plistPath, reason: reason)
        return StartupActionFailure(name: item.label, path: item.plistPath, reason: reason)
    }
}
