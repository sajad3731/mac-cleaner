import Foundation
import MacCleanerShared

public actor Cleaner {
    public init() {}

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
        var allowedRoots = policy.userAllowedCleanupRoots
        if let tempCacheRoot = environment.darwinUserCacheDirectory {
            allowedRoots.append(tempCacheRoot)
        }

        var freedBytes: Int64 = 0
        var cleanedCount = 0
        var emptiedTrashCount = 0
        var skippedItems: [CleanupSkippedItem] = []

        for item in items where item.isSelected {
            try Task.checkCancellation()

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
                let context: PathValidationContext = contentsOnly
                    ? .directoryContents(allowedRoots: allowedRoots)
                    : .cleanupOrLeftover(allowedRoots: allowedRoots)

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
}
