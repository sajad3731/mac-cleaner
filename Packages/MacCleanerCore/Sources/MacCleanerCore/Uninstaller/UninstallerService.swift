import AppKit
import Darwin
import Foundation
import MacCleanerShared

public enum RunningAppAction: Sendable {
    case quit
    case forceQuit
    case skip
}

public protocol UninstallerRuntimeProviding: Sendable {
    func runningInstances(bundleIdentifier: String) -> [pid_t]
    func terminateApplication(pid: pid_t, force: Bool) -> Bool
    /// Boots the job out of `gui/<uid>`. Not being loaded is not an error.
    func bootoutUserAgent(uid: UInt32, plistPath: String) throws
    func recycleToTrash(url: URL) async throws -> URL?
    /// Processes visible to the user, used to stop an app's background helpers before removal.
    func runningProcesses() -> [RunningProcessInfo]
    /// SIGTERM, then SIGKILL after a grace period. Returns true once the process is gone.
    func terminateProcess(pid: pid_t) async -> Bool
}

extension UninstallerRuntimeProviding {
    public func runningProcesses() -> [RunningProcessInfo] { [] }
    public func terminateProcess(pid: pid_t) async -> Bool { true }
}

public struct LiveUninstallerRuntime: UninstallerRuntimeProviding {
    public init() {}

    public func runningInstances(bundleIdentifier: String) -> [pid_t] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).map(\.processIdentifier)
    }

    public func terminateApplication(pid: pid_t, force: Bool) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else {
            return true
        }
        return force ? app.forceTerminate() : app.terminate()
    }

    public func bootoutUserAgent(uid: UInt32, plistPath: String) throws {
        // Prefer the service target: `bootout <domain> <plist>` reports "Input/output error"
        // for jobs that are simply not loaded, and works only if the plist still matches.
        if let label = LaunchdJob.read(plistPath: plistPath)?.label {
            let target = "gui/\(uid)/\(label)"
            guard Self.runLaunchctl(["print", target]).status == 0 else { return }
            let result = Self.runLaunchctl(["bootout", target])
            if result.status != 0, !result.message.isEmpty {
                throw NSError(domain: "MacCleanerLaunchctl", code: Int(result.status), userInfo: [
                    NSLocalizedDescriptionKey: result.message
                ])
            }
            return
        }

        let result = Self.runLaunchctl(["bootout", "gui/\(uid)", plistPath])
        if result.status != 0 {
            let msg = result.message
            if msg.localizedCaseInsensitiveContains("Could not find service")
                || msg.localizedCaseInsensitiveContains("No such process")
                || msg.localizedCaseInsensitiveContains("Input/output error") {
                return
            }
            if !msg.isEmpty {
                throw NSError(domain: "MacCleanerLaunchctl", code: Int(result.status), userInfo: [
                    NSLocalizedDescriptionKey: msg
                ])
            }
        }
    }

    private static func runLaunchctl(_ arguments: [String]) -> (status: Int32, message: String) {
        do {
            let output = try ProcessRunner.run("/bin/launchctl", arguments: arguments, captureStandardOutput: false)
            return (output.status, output.standardErrorText)
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    public func runningProcesses() -> [RunningProcessInfo] {
        ProcessInspector.allProcesses()
    }

    public func terminateProcess(pid: pid_t) async -> Bool {
        guard pid > 1, pid != getpid() else { return false }
        if kill(pid, SIGTERM) != 0 {
            return errno == ESRCH
        }
        for _ in 0..<30 {
            if kill(pid, 0) != 0 { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        _ = kill(pid, SIGKILL)
        try? await Task.sleep(for: .milliseconds(200))
        return kill(pid, 0) != 0
    }

    public func recycleToTrash(url: URL) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.main.async {
                NSWorkspace.shared.recycle([url]) { newURLs, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: newURLs[url])
                    }
                }
            }
        }
    }
}

public struct UninstallSelectionPlan: Sendable {
    public let app: InstalledApp
    public let leftovers: [LeftoverItem]

    public init(app: InstalledApp, leftovers: [LeftoverItem]) {
        self.app = app
        self.leftovers = leftovers
    }
}

public actor UninstallerService {
    private let helperClient: HelperClient

    public init(helperClient: HelperClient = HelperClient()) {
        self.helperClient = helperClient
    }

    /// A file or folder (app bundle or leftover) that goes to the Trash.
    private struct FileTarget {
        let displayName: String
        let path: String
        let kind: UninstallOutcomeItem.Kind
        let estimatedBytes: Int64
    }

    /// Order of work, so background jobs cannot respawn or rewrite files mid-removal:
    /// 1. Quit the app itself (asks the user), validate every path.
    /// 2. Boot out its launch agents in the user's GUI domain and stop its user-owned processes.
    /// 3. One privileged batch (helper, or a single administrator prompt): boot out launch daemons,
    ///    stop root-owned processes, move root-owned items to the Trash, forget package receipts.
    /// 4. Move the user-owned items to the Trash.
    /// A failure on one item never blocks the others; every result is reported per item.
    public func uninstall(
        plans: [UninstallSelectionPlan],
        homeDirectory: String = NSHomeDirectory(),
        allowedApplicationRoots: [String]? = nil,
        systemLeftoverRoots: [String] = PathPolicy.systemAllowedUninstallerRoots + PathPolicy.sharedVendorRoots,
        uid: UInt32 = getuid(),
        gid: UInt32 = getgid(),
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil,
        runtime: any UninstallerRuntimeProviding = LiveUninstallerRuntime(),
        privilegedExecutor: (any PrivilegedExecuting)? = nil,
        promptRunningApp: @escaping @Sendable (InstalledApp, Bool) async -> RunningAppAction = { _, isForcePhase in
            isForcePhase ? .skip : .quit
        }
    ) async throws -> UninstallReport {
        let logger = try ActionLogger(
            operationName: "Uninstall",
            isDryRun: dryRun,
            logsDirectory: logsDirectory
        )

        let home = PathPolicy.cleanLexicalPath(homeDirectory)
        let policy = PathPolicy(homeDirectory: home)
        let appRoots = (allowedApplicationRoots ?? ["/Applications", "\(home)/Applications"]).map(PathPolicy.cleanLexicalPath)
        let leftoverRoots = policy.userAllowedUninstallerRoots + systemLeftoverRoots.map(PathPolicy.cleanLexicalPath)
        let validator = PrivilegedOperationValidator(
            homeDirectory: home,
            applicationRoots: appRoots,
            leftoverRoots: leftoverRoots,
            trashOwnerUID: uid,
            trashOwnerGID: gid
        )
        let executor = privilegedExecutor ?? DefaultPrivilegedExecutor(helperClient: helperClient)

        var succeeded: [UninstallOutcomeItem] = []
        var failed: [UninstallOutcomeItem] = []
        var totalBytesMoved: Int64 = 0

        // MARK: 1. Validate and quit running apps
        var acceptedApps: [InstalledApp] = []
        var fileTargets: [FileTarget] = []
        var seenTargetPaths = Set<String>()
        var agentPlists: [LeftoverItem] = []
        var daemonPlists: [LeftoverItem] = []
        var receipts: [LeftoverItem] = []

        for plan in plans {
            try Task.checkCancellation()
            let app = plan.app

            // A removed app has no bundle to validate, quit, or move; only its leftovers are handled.
            if !app.isRemoved {
                do {
                    _ = try policy.validate(path: app.bundleURL.path, context: .applicationBundle(allowedRoots: appRoots))
                } catch {
                    failed.append(await Self.failure(logger, app.name, app.bundleURL.path, .appBundle, error.localizedDescription))
                    continue
                }

                guard await quitIfRunning(app, dryRun: dryRun, runtime: runtime, logger: logger, promptRunningApp: promptRunningApp) else {
                    failed.append(await Self.failure(logger, app.name, app.bundleURL.path, .appBundle, "Application is still running; uninstall was skipped."))
                    continue
                }
            }
            acceptedApps.append(app)

            let bundlePath = PathPolicy.cleanLexicalPath(app.bundleURL.path)
            if !app.isRemoved, seenTargetPaths.insert(bundlePath.lowercased()).inserted {
                fileTargets.append(FileTarget(displayName: app.name, path: bundlePath, kind: .appBundle, estimatedBytes: app.bundleSizeBytes))
            }

            for leftover in plan.leftovers where leftover.isSelected {
                if leftover.kind == .packageReceipt {
                    receipts.append(leftover)
                    continue
                }
                let validPath: String
                do {
                    validPath = try validator.validateRemovable(path: leftover.path)
                } catch {
                    failed.append(await Self.failure(logger, leftover.displayName, leftover.path, .leftover, error.localizedDescription))
                    continue
                }
                switch leftover.kind {
                case .userLaunchAgent, .systemLaunchAgent:
                    agentPlists.append(leftover)
                case .systemLaunchDaemon:
                    daemonPlists.append(leftover)
                default:
                    break
                }
                if seenTargetPaths.insert(validPath.lowercased()).inserted {
                    fileTargets.append(
                        FileTarget(displayName: leftover.displayName, path: validPath, kind: .leftover, estimatedBytes: leftover.sizeBytes)
                    )
                }
            }
        }

        // MARK: 2. Stop user-domain launch agents and user-owned processes
        for agent in agentPlists {
            if dryRun {
                await logger.log(action: "BOOTOUT_AGENT", path: agent.path, reason: "Dry run: would boot out gui/\(uid) agent")
                succeeded.append(UninstallOutcomeItem(displayName: agent.displayName, path: agent.path, kind: .launchAgent, status: .dryRun))
                continue
            }
            do {
                try runtime.bootoutUserAgent(uid: uid, plistPath: agent.path)
                await logger.log(action: "BOOTOUT_AGENT", path: agent.path)
                succeeded.append(UninstallOutcomeItem(displayName: agent.displayName, path: agent.path, kind: .launchAgent, status: .bootedOut))
            } catch {
                await logger.log(action: "BOOTOUT_WARN", path: agent.path, reason: error.localizedDescription)
            }
        }

        var privilegedOps: [PrivilegedOperation] = []
        var privilegedLabels: [(name: String, path: String, kind: UninstallOutcomeItem.Kind, bytes: Int64)] = []

        for daemon in daemonPlists {
            privilegedOps.append(.bootoutDaemon(plistPath: daemon.path, label: LaunchdJob.read(plistPath: daemon.path)?.label))
            privilegedLabels.append((daemon.displayName, daemon.path, .launchDaemon, 0))
        }

        let removalRoots = fileTargets.map(\.path)
        let matches = ProcessInspector.processes(insideAnyOf: removalRoots, from: runtime.runningProcesses())
        for (process, root) in matches {
            let name = (process.executablePath as NSString).lastPathComponent
            if dryRun {
                await logger.log(action: "STOP_PROCESS", path: process.executablePath, reason: "Dry run: would stop PID \(process.pid)")
                succeeded.append(UninstallOutcomeItem(displayName: name, path: process.executablePath, kind: .process, status: .dryRun))
            } else if process.uid == uid {
                if await runtime.terminateProcess(pid: process.pid) {
                    await logger.log(action: "STOPPED", path: process.executablePath, reason: "PID \(process.pid)")
                    succeeded.append(UninstallOutcomeItem(displayName: name, path: process.executablePath, kind: .process, status: .terminated))
                } else {
                    failed.append(await Self.failure(logger, name, process.executablePath, .process, "Process \(process.pid) did not stop."))
                }
            } else {
                privilegedOps.append(.terminateProcess(pid: process.pid, executableRoot: root))
                privilegedLabels.append((name, process.executablePath, .process, 0))
            }
        }

        // MARK: 3. Split Trash moves by who can perform them
        var userTargets: [FileTarget] = []
        var reservedTrashNames = Set<String>()
        let trashDirectory = validator.trashDirectory
        for target in fileTargets.sorted(by: { Self.depth($0.path) > Self.depth($1.path) }) {
            if SafeFileOps.requiresPrivilegeToMove(atPath: target.path, uid: uid) {
                let bytes = Self.measure(target)
                let destination = Self.uniqueTrashDestination(
                    for: target.path,
                    trashDirectory: trashDirectory,
                    reserved: &reservedTrashNames
                )
                privilegedOps.append(.moveToTrash(source: target.path, destination: destination))
                privilegedLabels.append((target.displayName, target.path, target.kind, bytes))
            } else {
                userTargets.append(target)
            }
        }

        for receipt in receipts {
            guard let pkgID = receipt.packageID else { continue }
            privilegedOps.append(.forgetPackage(id: pkgID))
            privilegedLabels.append((pkgID, pkgID, .packageReceipt, 0))
        }

        // MARK: 4. One privileged batch
        if !privilegedOps.isEmpty {
            if dryRun {
                for (operation, label) in zip(privilegedOps, privilegedLabels) {
                    await logger.log(
                        action: "PRIVILEGED",
                        path: label.path,
                        bytes: label.bytes,
                        reason: "Dry run: would \(Self.describe(operation)) with administrator rights"
                    )
                    if case .moveToTrash = operation {
                        totalBytesMoved += label.bytes
                    }
                    succeeded.append(UninstallOutcomeItem(
                        displayName: label.name, path: label.path, kind: label.kind, status: .dryRun, bytesAffected: label.bytes
                    ))
                }
            } else {
                let appNames = acceptedApps.map(\.name).joined(separator: ", ")
                let prompt = "Mac Cleaner needs administrator access to stop the background services of \(appNames) and move its system-owned files to the Trash."
                let results: [PrivilegedOperationResult]
                do {
                    results = try await executor.execute(privilegedOps, validator: validator, prompt: prompt)
                } catch {
                    let reason = error.localizedDescription
                    results = Array(repeating: PrivilegedOperationResult(status: .failed(reason)), count: privilegedOps.count)
                }

                for (index, operation) in privilegedOps.enumerated() {
                    let label = privilegedLabels[index]
                    let result = index < results.count ? results[index] : PrivilegedOperationResult(status: .failed("No result."))
                    switch result.status {
                    case .failed(let reason):
                        failed.append(await Self.failure(logger, label.name, label.path, label.kind, reason))
                    case .notNeeded(let note):
                        await logger.log(action: "NOT_NEEDED", path: label.path, reason: note)
                    case .done:
                        switch operation {
                        case .bootoutDaemon:
                            await logger.log(action: "BOOTOUT_DAEMON", path: label.path)
                            succeeded.append(UninstallOutcomeItem(displayName: label.name, path: label.path, kind: .launchDaemon, status: .bootedOut))
                        case .terminateProcess(let pid, _):
                            await logger.log(action: "STOPPED", path: label.path, reason: "PID \(pid), as administrator")
                            succeeded.append(UninstallOutcomeItem(displayName: label.name, path: label.path, kind: .process, status: .terminated))
                        case .moveToTrash(_, let destination):
                            await logger.log(action: "TRASHED_ROOT", path: label.path, bytes: label.bytes, reason: "-> \(destination)")
                            totalBytesMoved += label.bytes
                            succeeded.append(UninstallOutcomeItem(
                                displayName: label.name,
                                path: label.path,
                                destinationPath: destination,
                                kind: label.kind,
                                status: .trashed,
                                bytesAffected: label.bytes
                            ))
                        case .forgetPackage:
                            await logger.log(action: "FORGET_PKG", path: label.path)
                            succeeded.append(UninstallOutcomeItem(displayName: label.name, path: label.path, kind: .packageReceipt, status: .forgotten))
                        }
                    }
                }
            }
        }

        // MARK: 5. User-owned Trash moves (deepest first)
        for target in userTargets {
            try Task.checkCancellation()
            var st = stat()
            guard lstat(target.path, &st) == 0 else {
                // Already gone, for example inside a folder moved earlier in this run.
                await logger.log(action: "NOT_FOUND", path: target.path, reason: "Item no longer exists.")
                continue
            }
            if dryRun {
                await logger.log(
                    action: target.kind == .appBundle ? "TRASH_APP" : "TRASH_LEFTOVER",
                    path: target.path,
                    bytes: target.estimatedBytes,
                    reason: "Dry run: would move to Trash"
                )
                totalBytesMoved += target.estimatedBytes
                succeeded.append(UninstallOutcomeItem(
                    displayName: target.displayName, path: target.path, kind: target.kind, status: .dryRun, bytesAffected: target.estimatedBytes
                ))
                continue
            }
            let bytes = Self.measure(target)
            do {
                let destination = try await runtime.recycleToTrash(url: URL(filePath: target.path))
                await logger.log(action: "TRASHED", path: target.path, bytes: bytes, reason: destination.map { "-> \($0.path)" })
                totalBytesMoved += bytes
                succeeded.append(UninstallOutcomeItem(
                    displayName: target.displayName,
                    path: target.path,
                    destinationPath: destination?.path,
                    kind: target.kind,
                    status: .trashed,
                    bytesAffected: bytes
                ))
            } catch {
                let reason = AppDataProtection.failureReason(for: target.path, error: error)
                failed.append(await Self.failure(logger, target.displayName, target.path, target.kind, reason))
            }
        }

        // An app counts as uninstalled only when its bundle is really gone from disk.
        // A removed app counts once none of its leftovers failed.
        let failedPaths = Set(failed.map(\.path))
        let completedApps = acceptedApps.filter { app in
            if app.isRemoved {
                let plan = plans.first { $0.app.id == app.id }
                return !(plan?.leftovers ?? []).contains { $0.isSelected && failedPaths.contains($0.path) }
            }
            if dryRun { return !failed.contains { $0.kind == .appBundle && $0.path == app.bundleURL.path } }
            var st = stat()
            return lstat(app.bundleURL.path, &st) != 0
        }

        try await logger.logSummary(
            "Processed \(plans.count) app(s), moved/simulated \(totalBytesMoved) bytes, \(succeeded.count) succeeded, \(failed.count) failed."
        )

        return UninstallReport(
            uninstalledApps: completedApps,
            succeededItems: succeeded,
            failedItems: failed,
            totalBytesMoved: totalBytesMoved,
            logFileURL: logger.logFileURL,
            isDryRun: dryRun
        )
    }

    /// Asks the user to quit the app if it is running. Returns false when it is still running.
    private func quitIfRunning(
        _ app: InstalledApp,
        dryRun: Bool,
        runtime: any UninstallerRuntimeProviding,
        logger: ActionLogger,
        promptRunningApp: @escaping @Sendable (InstalledApp, Bool) async -> RunningAppAction
    ) async -> Bool {
        guard let bundleID = app.bundleIdentifier, !bundleID.isEmpty else { return true }
        let runningPIDs = runtime.runningInstances(bundleIdentifier: bundleID)
        guard !runningPIDs.isEmpty else { return true }

        let initialAction = await promptRunningApp(app, false)
        if initialAction == .skip {
            return false
        }
        let forceImmediately = initialAction == .forceQuit
        if dryRun {
            await logger.log(
                action: forceImmediately ? "FORCE_QUIT" : "QUIT",
                path: app.bundleURL.path,
                reason: "Dry run: would terminate running app"
            )
            return true
        }
        for pid in runningPIDs {
            _ = runtime.terminateApplication(pid: pid, force: forceImmediately)
        }
        if forceImmediately {
            return await Self.waitUntilQuit(bundleID, runtime: runtime, seconds: 3)
        }
        // Apps that save documents on quit need a moment before the user is asked to force them.
        if await Self.waitUntilQuit(bundleID, runtime: runtime, seconds: 5) { return true }
        guard await promptRunningApp(app, true) == .forceQuit else { return false }
        for pid in runtime.runningInstances(bundleIdentifier: bundleID) {
            _ = runtime.terminateApplication(pid: pid, force: true)
        }
        return await Self.waitUntilQuit(bundleID, runtime: runtime, seconds: 3)
    }

    /// Polls until no instance is left. False when one still runs after `seconds`.
    private static func waitUntilQuit(
        _ bundleID: String,
        runtime: any UninstallerRuntimeProviding,
        seconds: Double
    ) async -> Bool {
        for _ in 0..<Int(seconds * 5) {
            if runtime.runningInstances(bundleIdentifier: bundleID).isEmpty { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return runtime.runningInstances(bundleIdentifier: bundleID).isEmpty
    }

    private static func failure(
        _ logger: ActionLogger,
        _ name: String,
        _ path: String,
        _ kind: UninstallOutcomeItem.Kind,
        _ reason: String
    ) async -> UninstallOutcomeItem {
        await logger.log(action: "SKIPPED", path: path, reason: reason)
        return UninstallOutcomeItem(displayName: name, path: path, kind: kind, status: .failed(reason: reason))
    }

    private static func depth(_ path: String) -> Int {
        path.split(separator: "/").count
    }

    private static func measure(_ target: FileTarget) -> Int64 {
        let measured = (try? SafeFileOps.allocatedSize(atPath: target.path)) ?? 0
        // Unreadable root-owned subfolders make a fresh walk come up short; keep the larger value.
        return max(measured, target.estimatedBytes)
    }

    private static func describe(_ operation: PrivilegedOperation) -> String {
        switch operation {
        case .bootoutDaemon: return "boot out the launch daemon"
        case .terminateProcess(let pid, _): return "stop process \(pid)"
        case .moveToTrash: return "move the item to the Trash"
        case .forgetPackage: return "forget the package receipt"
        }
    }

    static func uniqueTrashDestination(
        for sourcePath: String,
        trashDirectory: String,
        reserved: inout Set<String>
    ) -> String {
        let name = (sourcePath as NSString).lastPathComponent as NSString
        let base = name.deletingPathExtension
        let ext = name.pathExtension
        func taken(_ candidate: String) -> Bool {
            var st = stat()
            return reserved.contains(candidate.lowercased()) || lstat(candidate, &st) == 0
        }
        var candidate = "\(trashDirectory)/\(name)"
        var counter = 2
        while taken(candidate) && counter < 10_000 {
            let candidateName = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = "\(trashDirectory)/\(candidateName)"
            counter += 1
        }
        if taken(candidate) {
            let suffix = UUID().uuidString.prefix(8)
            candidate = "\(trashDirectory)/\(ext.isEmpty ? "\(base)-\(suffix)" : "\(base)-\(suffix).\(ext)")"
        }
        reserved.insert(candidate.lowercased())
        return candidate
    }
}
