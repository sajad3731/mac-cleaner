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
    func bootoutUserAgent(uid: UInt32, plistPath: String) throws
    func recycleToTrash(url: URL) async throws -> URL?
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
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = ["bootout", "gui/\(uid)", plistPath]
        let stderr = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderr
        try process.run()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // Exit codes 3 / 5 / 113 often indicate the service was not loaded; treat loaded-only errors cleanly.
        if process.terminationStatus != 0 {
            let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if msg.localizedCaseInsensitiveContains("Could not find service")
                || msg.localizedCaseInsensitiveContains("No such process") {
                return
            }
            if !msg.isEmpty {
                throw NSError(domain: "MacCleanerLaunchctl", code: Int(process.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: msg
                ])
            }
        }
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

    public func uninstall(
        plans: [UninstallSelectionPlan],
        homeDirectory: String = NSHomeDirectory(),
        allowedApplicationRoots: [String]? = nil,
        uid: UInt32 = getuid(),
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil,
        runtime: any UninstallerRuntimeProviding = LiveUninstallerRuntime(),
        promptRunningApp: @escaping @Sendable (InstalledApp, Bool) async -> RunningAppAction = { _, isForcePhase in
            isForcePhase ? .skip : .quit
        }
    ) async throws -> UninstallReport {
        let logger = try ActionLogger(
            operationName: "Uninstall",
            isDryRun: dryRun,
            logsDirectory: logsDirectory
        )

        let policy = PathPolicy(homeDirectory: homeDirectory)
        let appRoots = allowedApplicationRoots ?? ["/Applications", "\(homeDirectory)/Applications"]
        let userLeftoverRoots = policy.userAllowedUninstallerRoots

        var succeeded: [UninstallOutcomeItem] = []
        var failed: [UninstallOutcomeItem] = []
        var totalBytesMoved: Int64 = 0
        var completedApps: [InstalledApp] = []

        for plan in plans {
            try Task.checkCancellation()
            let app = plan.app

            // 1. Validate app bundle path via PathPolicy before doing anything.
            do {
                _ = try policy.validate(
                    path: app.bundleURL.path,
                    context: .applicationBundle(allowedRoots: appRoots)
                )
            } catch {
                let reason = error.localizedDescription
                await logger.log(action: "SKIPPED", path: app.bundleURL.path, reason: reason)
                failed.append(
                    UninstallOutcomeItem(
                        displayName: app.name,
                        path: app.bundleURL.path,
                        kind: .appBundle,
                        status: .failed(reason: reason)
                    )
                )
                continue
            }

            // 2. If running, ask user to quit (terminate(), then offer force quit).
            if let bundleID = app.bundleIdentifier, !bundleID.isEmpty {
                let runningPIDs = runtime.runningInstances(bundleIdentifier: bundleID)
                if !runningPIDs.isEmpty {
                    let initialAction = await promptRunningApp(app, false)
                    switch initialAction {
                    case .skip:
                        let reason = "Application is currently running and user skipped uninstall."
                        await logger.log(action: "SKIPPED", path: app.bundleURL.path, reason: reason)
                        failed.append(
                            UninstallOutcomeItem(
                                displayName: app.name,
                                path: app.bundleURL.path,
                                kind: .appBundle,
                                status: .failed(reason: reason)
                            )
                        )
                        continue
                    case .quit, .forceQuit:
                        let forceImmediately = (initialAction == .forceQuit)
                        if dryRun {
                            await logger.log(
                                action: forceImmediately ? "FORCE_QUIT" : "QUIT",
                                path: app.bundleURL.path,
                                reason: "Dry run: would terminate running app"
                            )
                        } else {
                            for pid in runningPIDs {
                                _ = runtime.terminateApplication(pid: pid, force: forceImmediately)
                            }
                            if !forceImmediately {
                                // Wait briefly for graceful quit before offering force quit.
                                try? await Task.sleep(for: .milliseconds(1200))
                                let stillRunning = runtime.runningInstances(bundleIdentifier: bundleID)
                                if !stillRunning.isEmpty {
                                    let forceAction = await promptRunningApp(app, true)
                                    if forceAction == .forceQuit {
                                        for pid in stillRunning {
                                            _ = runtime.terminateApplication(pid: pid, force: true)
                                        }
                                        try? await Task.sleep(for: .milliseconds(400))
                                    } else {
                                        let reason = "Application did not quit."
                                        await logger.log(action: "SKIPPED", path: app.bundleURL.path, reason: reason)
                                        failed.append(
                                            UninstallOutcomeItem(
                                                displayName: app.name,
                                                path: app.bundleURL.path,
                                                kind: .appBundle,
                                                status: .failed(reason: reason)
                                            )
                                        )
                                        continue
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let checkedLeftovers = plan.leftovers.filter(\.isSelected)

            // 3. Move app bundle to Trash first; everything else depends on it succeeding.
            if dryRun {
                await logger.log(
                    action: "TRASH_APP",
                    path: app.bundleURL.path,
                    bytes: app.bundleSizeBytes,
                    reason: "Dry run: would move app bundle to Trash"
                )
                totalBytesMoved += app.bundleSizeBytes
                succeeded.append(
                    UninstallOutcomeItem(
                        displayName: app.name,
                        path: app.bundleURL.path,
                        kind: .appBundle,
                        status: .dryRun,
                        bytesAffected: app.bundleSizeBytes
                    )
                )
                completedApps.append(app)
            } else {
                do {
                    _ = try policy.validate(
                        path: app.bundleURL.path,
                        context: .applicationBundle(allowedRoots: appRoots)
                    )
                    let dest = try await runtime.recycleToTrash(url: app.bundleURL)
                    await logger.log(
                        action: "TRASHED",
                        path: app.bundleURL.path,
                        bytes: app.bundleSizeBytes,
                        reason: dest.map { "-> \($0.path)" }
                    )
                    totalBytesMoved += app.bundleSizeBytes
                    succeeded.append(
                        UninstallOutcomeItem(
                            displayName: app.name,
                            path: app.bundleURL.path,
                            destinationPath: dest?.path,
                            kind: .appBundle,
                            status: .trashed,
                            bytesAffected: app.bundleSizeBytes
                        )
                    )
                    completedApps.append(app)
                } catch {
                    let reason = error.localizedDescription
                    await logger.log(action: "SKIPPED", path: app.bundleURL.path, reason: reason)
                    failed.append(
                        UninstallOutcomeItem(
                            displayName: app.name,
                            path: app.bundleURL.path,
                            kind: .appBundle,
                            status: .failed(reason: reason)
                        )
                    )
                    // Keep launch items, leftovers, and receipts: the app is still installed.
                    await logger.log(
                        action: "KEPT",
                        path: app.bundleURL.path,
                        reason: "App could not be moved to Trash; its leftovers and launch items were left untouched."
                    )
                    continue
                }
            }

            // 4. Boot out LaunchAgents (user and /Library) in the user's gui domain
            for leftover in checkedLeftovers where leftover.kind == .userLaunchAgent || leftover.kind == .systemLaunchAgent {
                if dryRun {
                    await logger.log(
                        action: "BOOTOUT_AGENT",
                        path: leftover.path,
                        reason: "Dry run: would boot out gui/\(uid) agent"
                    )
                    succeeded.append(
                        UninstallOutcomeItem(
                            displayName: leftover.displayName,
                            path: leftover.path,
                            kind: .launchAgent,
                            status: .dryRun
                        )
                    )
                } else {
                    do {
                        try runtime.bootoutUserAgent(uid: uid, plistPath: leftover.path)
                        await logger.log(action: "BOOTOUT_AGENT", path: leftover.path)
                        succeeded.append(
                            UninstallOutcomeItem(
                                displayName: leftover.displayName,
                                path: leftover.path,
                                kind: .launchAgent,
                                status: .bootedOut
                            )
                        )
                    } catch {
                        await logger.log(action: "BOOTOUT_WARN", path: leftover.path, reason: error.localizedDescription)
                    }
                }
            }

            // 5. Boot out system LaunchDaemons (via helper)
            for leftover in checkedLeftovers where leftover.kind == .systemLaunchDaemon {
                if dryRun {
                    await logger.log(
                        action: "BOOTOUT_DAEMON",
                        path: leftover.path,
                        reason: "Dry run: would boot out daemon via helper"
                    )
                    succeeded.append(
                        UninstallOutcomeItem(
                            displayName: leftover.displayName,
                            path: leftover.path,
                            kind: .launchDaemon,
                            status: .dryRun
                        )
                    )
                } else {
                    do {
                        try await helperClient.bootoutLaunchDaemon(plistPath: leftover.path, dryRun: false)
                        await logger.log(action: "BOOTOUT_DAEMON", path: leftover.path)
                        succeeded.append(
                            UninstallOutcomeItem(
                                displayName: leftover.displayName,
                                path: leftover.path,
                                kind: .launchDaemon,
                                status: .bootedOut
                            )
                        )
                    } catch {
                        let reason = error.localizedDescription
                        await logger.log(action: "SKIPPED", path: leftover.path, reason: reason)
                        failed.append(
                            UninstallOutcomeItem(
                                displayName: leftover.displayName,
                                path: leftover.path,
                                kind: .launchDaemon,
                                status: .failed(reason: reason)
                            )
                        )
                    }
                }
            }

            // 6. Move checked user leftovers to Trash
            for leftover in checkedLeftovers where !leftover.requiresHelper {
                do {
                    let validPath = try policy.validate(
                        path: leftover.path,
                        context: .cleanupOrLeftover(allowedRoots: userLeftoverRoots)
                    )
                    if dryRun {
                        await logger.log(
                            action: "TRASH_LEFTOVER",
                            path: validPath,
                            bytes: leftover.sizeBytes,
                            reason: "Dry run: would move leftover to Trash"
                        )
                        totalBytesMoved += leftover.sizeBytes
                        succeeded.append(
                            UninstallOutcomeItem(
                                displayName: leftover.displayName,
                                path: validPath,
                                kind: .leftover,
                                status: .dryRun,
                                bytesAffected: leftover.sizeBytes
                            )
                        )
                    } else {
                        let dest = try await runtime.recycleToTrash(url: URL(filePath: validPath))
                        await logger.log(
                            action: "TRASHED",
                            path: validPath,
                            bytes: leftover.sizeBytes,
                            reason: dest.map { "-> \($0.path)" }
                        )
                        totalBytesMoved += leftover.sizeBytes
                        succeeded.append(
                            UninstallOutcomeItem(
                                displayName: leftover.displayName,
                                path: validPath,
                                destinationPath: dest?.path,
                                kind: .leftover,
                                status: .trashed,
                                bytesAffected: leftover.sizeBytes
                            )
                        )
                    }
                } catch {
                    let reason = error.localizedDescription
                    await logger.log(action: "SKIPPED", path: leftover.path, reason: reason)
                    failed.append(
                        UninstallOutcomeItem(
                            displayName: leftover.displayName,
                            path: leftover.path,
                            kind: .leftover,
                            status: .failed(reason: reason)
                        )
                    )
                }
            }

            // 7. Move checked root leftovers to user Trash via helper
            for leftover in checkedLeftovers where leftover.requiresHelper && leftover.kind != .packageReceipt {
                if dryRun {
                    await logger.log(
                        action: "TRASH_ROOT_LEFTOVER",
                        path: leftover.path,
                        bytes: leftover.sizeBytes,
                        reason: "Dry run: would move root item to Trash via helper"
                    )
                    totalBytesMoved += leftover.sizeBytes
                    succeeded.append(
                        UninstallOutcomeItem(
                            displayName: leftover.displayName,
                            path: leftover.path,
                            kind: .leftover,
                            status: .dryRun,
                            bytesAffected: leftover.sizeBytes
                        )
                    )
                } else {
                    do {
                        let opResults = try await helperClient.moveToUserTrash(
                            path: leftover.path,
                            uid: uid,
                            dryRun: false
                        )
                        for res in opResults {
                            switch res.status {
                            case .trashed, .deleted, .dryRun:
                                await logger.log(
                                    action: "TRASHED_ROOT",
                                    path: res.path,
                                    bytes: leftover.sizeBytes,
                                    reason: res.destinationPath.map { "-> \($0)" }
                                )
                                totalBytesMoved += leftover.sizeBytes
                                succeeded.append(
                                    UninstallOutcomeItem(
                                        displayName: leftover.displayName,
                                        path: res.path,
                                        destinationPath: res.destinationPath,
                                        kind: .leftover,
                                        status: .trashed,
                                        bytesAffected: leftover.sizeBytes
                                    )
                                )
                            case .skipped:
                                let reason = res.reason ?? "Skipped by helper"
                                await logger.log(action: "SKIPPED", path: res.path, reason: reason)
                                failed.append(
                                    UninstallOutcomeItem(
                                        displayName: leftover.displayName,
                                        path: res.path,
                                        kind: .leftover,
                                        status: .failed(reason: reason)
                                    )
                                )
                            }
                        }
                    } catch {
                        let reason = error.localizedDescription
                        await logger.log(action: "SKIPPED", path: leftover.path, reason: reason)
                        failed.append(
                            UninstallOutcomeItem(
                                displayName: leftover.displayName,
                                path: leftover.path,
                                kind: .leftover,
                                status: .failed(reason: reason)
                            )
                        )
                    }
                }
            }

            // 8. Forget checked package receipts via helper
            for leftover in checkedLeftovers where leftover.kind == .packageReceipt {
                guard let pkgID = leftover.packageID else { continue }
                if dryRun {
                    await logger.log(
                        action: "FORGET_PKG",
                        path: pkgID,
                        reason: "Dry run: would forget package receipt via helper"
                    )
                    succeeded.append(
                        UninstallOutcomeItem(
                            displayName: pkgID,
                            path: pkgID,
                            kind: .packageReceipt,
                            status: .dryRun
                        )
                    )
                } else {
                    do {
                        try await helperClient.forgetPackageReceipt(pkgID: pkgID, dryRun: false)
                        await logger.log(action: "FORGET_PKG", path: pkgID)
                        succeeded.append(
                            UninstallOutcomeItem(
                                displayName: pkgID,
                                path: pkgID,
                                kind: .packageReceipt,
                                status: .forgotten
                            )
                        )
                    } catch {
                        let reason = error.localizedDescription
                        await logger.log(action: "SKIPPED", path: pkgID, reason: reason)
                        failed.append(
                            UninstallOutcomeItem(
                                displayName: pkgID,
                                path: pkgID,
                                kind: .packageReceipt,
                                status: .failed(reason: reason)
                            )
                        )
                    }
                }
            }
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
}
