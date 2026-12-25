import Foundation
import MacCleanerShared

public actor Cleaner {
    private let helperClient: HelperClient

    public init(helperClient: HelperClient = HelperClient()) {
        self.helperClient = helperClient
    }

    public func clean(
        items: [CleanupItem],
        environment: CleanupEnvironment,
        dryRun: Bool = DryRunConfig.isEnabled(),
        logsDirectory: URL? = nil
    ) async throws -> CleanupReport {
        let logger = try ActionLogger(
            operationName: "Cleanup",
            isDryRun: dryRun,
            logsDirectory: logsDirectory,
            date: environment.now
        )

        let policy = PathPolicy(homeDirectory: environment.homeDirectory)
        var userAllowedRoots = policy.userAllowedCleanupRoots
        if let tempCacheRoot = environment.darwinUserCacheDirectory {
            userAllowedRoots.append(tempCacheRoot)
        }
        let systemAllowedRoots = [
            "\(environment.systemLibraryDirectory)/Caches",
            "\(environment.systemLibraryDirectory)/Logs",
            environment.privateVarLogDirectory
        ]

        var freedBytes: Int64 = 0
        var cleanedCount = 0
        var emptiedTrashCount = 0
        var skippedItems: [CleanupSkippedItem] = []

        for item in items where item.isSelected {
            try Task.checkCancellation()

            if let reason = Self.reasonToKeep(item, environment: environment) {
                await logger.log(action: "SKIPPED", path: item.path, reason: reason)
                skippedItems.append(CleanupSkippedItem(path: item.path, reason: reason))
                continue
            }

            switch item.action {
            case .simctlDeleteUnavailable:
                if dryRun {
                    await logger.log(
                        action: "SIMCTL",
                        path: "xcrun simctl delete unavailable",
                        bytes: item.sizeBytes,
                        reason: "Dry run: would delete unavailable simulators"
                    )
                    freedBytes += item.sizeBytes
                    cleanedCount += 1
                } else {
                    do {
                        _ = try environment.simctlProvider.deleteUnavailableSimulators()
                        await logger.log(
                            action: "SIMCTL",
                            path: "xcrun simctl delete unavailable",
                            bytes: item.sizeBytes
                        )
                        freedBytes += item.sizeBytes
                        cleanedCount += 1
                    } catch {
                        let reason = error.localizedDescription
                        await logger.log(action: "SKIPPED", path: item.path, reason: reason)
                        skippedItems.append(CleanupSkippedItem(path: item.path, reason: reason))
                    }
                }

            case .permanentDelete, .permanentDeleteContents, .emptyTrash:
                let contentsOnly = item.action == .permanentDeleteContents

                if item.categoryID.isSystemLevel {
                    let opResults: [HelperOperationItemResult]
                    if dryRun {
                        let context: PathValidationContext = contentsOnly
                            ? .directoryContents(allowedRoots: systemAllowedRoots)
                            : .cleanupOrLeftover(allowedRoots: systemAllowedRoots)
                        opResults = SafeFileOps.deleteSafely(
                            path: item.path,
                            contentsOnly: contentsOnly,
                            policy: policy,
                            context: context,
                            dryRun: true
                        )
                    } else {
                        do {
                            if contentsOnly {
                                opResults = try await helperClient.removeContents(
                                    ofAllowlistedDirectory: item.path,
                                    dryRun: false
                                )
                            } else {
                                opResults = try await helperClient.removeItems(
                                    paths: [item.path],
                                    dryRun: false
                                )
                            }
                        } catch {
                            let reason = error.localizedDescription
                            await logger.log(action: "SKIPPED", path: item.path, reason: reason)
                            skippedItems.append(CleanupSkippedItem(path: item.path, reason: reason))
                            continue
                        }
                    }

                    for opResult in opResults {
                        switch opResult.status {
                        case .deleted, .dryRun:
                            await logger.log(
                                action: "DELETED_SYSTEM",
                                path: opResult.path,
                                bytes: opResult.bytesAffected,
                                reason: opResult.reason
                            )
                            freedBytes += opResult.bytesAffected
                            cleanedCount += 1
                        case .trashed:
                            await logger.log(action: "TRASHED", path: opResult.path, bytes: opResult.bytesAffected)
                            freedBytes += opResult.bytesAffected
                            cleanedCount += 1
                        case .skipped:
                            let reason = opResult.reason ?? "Skipped"
                            await logger.log(action: "SKIPPED", path: opResult.path, reason: reason)
                            skippedItems.append(CleanupSkippedItem(path: opResult.path, reason: reason))
                        }
                    }
                    continue
                }

                let context: PathValidationContext = contentsOnly
                    ? .directoryContents(allowedRoots: userAllowedRoots)
                    : .cleanupOrLeftover(allowedRoots: userAllowedRoots)

                let opResults = SafeFileOps.deleteSafely(
                    path: item.path,
                    contentsOnly: contentsOnly,
                    policy: policy,
                    context: context,
                    dryRun: dryRun
                )

                for opResult in opResults {
                    switch opResult.status {
                    case .deleted, .dryRun:
                        let actionLabel = item.action == .emptyTrash ? "TRASH_EMPTY" : "DELETED"
                        await logger.log(
                            action: actionLabel,
                            path: opResult.path,
                            bytes: opResult.bytesAffected,
                            reason: opResult.reason
                        )
                        freedBytes += opResult.bytesAffected
                        if item.action == .emptyTrash {
                            emptiedTrashCount += 1
                        } else {
                            cleanedCount += 1
                        }
                    case .trashed:
                        await logger.log(action: "TRASHED", path: opResult.path, bytes: opResult.bytesAffected)
                        freedBytes += opResult.bytesAffected
                        cleanedCount += 1
                    case .skipped:
                        let reason = opResult.reason ?? "Skipped"
                        await logger.log(action: "SKIPPED", path: opResult.path, reason: reason)
                        skippedItems.append(CleanupSkippedItem(path: opResult.path, reason: reason))
                    }
                }
            }
        }

        try await logger.logSummary(
            "Cleaned \(cleanedCount) items, emptied \(emptiedTrashCount) trash items, skipped \(skippedItems.count), total \(freedBytes) bytes."
        )

        return CleanupReport(
            freedBytes: freedBytes,
            cleanedCount: cleanedCount,
            emptiedTrashCount: emptiedTrashCount,
            skippedItems: skippedItems,
            logFileURL: logger.logFileURL,
            isDryRun: dryRun
        )
    }

    /// Scan results can stay on screen for hours. Applies the exclusions and the running-app rule
    /// again with the state at cleaning time.
    private static func reasonToKeep(_ item: CleanupItem, environment: CleanupEnvironment) -> String? {
        let settings = environment.settings
        if settings.exclusions.contains(where: { $0.excludes(path: item.path, bundleID: item.bundleIdentifier) }) {
            return "Excluded in Settings."
        }
        guard settings.skipRunningAppCaches else { return nil }
        switch item.categoryID {
        case .userCaches, .userLogs, .temporaryCaches:
            let url = URL(filePath: item.path)
            let name = url.lastPathComponent
            // Crash reports are finished files; the scanner lists them for running apps too.
            guard url.deletingLastPathComponent().lastPathComponent != "DiagnosticReports" else { return nil }
            return environment.runningApps.matches(name: name, bundleIdentifier: name)
                ? "The app using this is running."
                : nil
        default:
            return nil
        }
    }
}
