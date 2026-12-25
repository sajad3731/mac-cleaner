import AppKit
import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class CleanupViewModel {
    public enum Phase: Equatable {
        case empty
        case scanning
        case results
        case cleaning
        case completed(CleanupReport)
    }

    public var phase: Phase = .empty
    public var categories: [CleanupCategoryResult] = []
    public var progressByCategory: [CleanupCategoryID: ScanCategoryProgress.Phase] = [:]
    public var expandedCategoryIDs: Set<CleanupCategoryID> = []
    public var isConfirmationPresented = false
    public var errorMessage: String?

    private let scanner = Scanner()
    private let cleaner = Cleaner()
    private var activeScanTask: Task<Void, Never>?
    /// Identifies the newest scan. A cancelled scan finishes asynchronously, after its
    /// replacement already started, and must not touch the newer scan's state.
    private var scanGeneration = 0

    public init() {}

    public var totalFoundBytes: Int64 {
        categories.reduce(0) { $0 + $1.totalBytes }
    }

    public var selectedItems: [CleanupItem] {
        categories.flatMap { $0.items.filter(\.isSelected) }
    }

    public var selectedBytes: Int64 {
        categories.reduce(0) { $0 + $1.selectedBytes }
    }

    public var selectedPermanentItems: [CleanupItem] {
        selectedItems.filter { $0.action != .emptyTrash }
    }

    public var selectedTrashItems: [CleanupItem] {
        selectedItems.filter { $0.action == .emptyTrash }
    }

    public var selectedPermanentBytes: Int64 {
        selectedPermanentItems.reduce(0) { $0 + $1.sizeBytes }
    }

    public var selectedTrashBytes: Int64 {
        selectedTrashItems.reduce(0) { $0 + $1.sizeBytes }
    }

    public func startScan(appState: AppState) {
        activeScanTask?.cancel()
        errorMessage = nil
        categories = []
        progressByCategory = Dictionary(
            uniqueKeysWithValues: CleanupCategoryID.allCases.map { ($0, .scanning) }
        )
        phase = .scanning
        scanGeneration += 1
        let generation = scanGeneration

        let settingsSnapshot = appState.settings.snapshot
        let runningApps = RunningAppSnapshot.current()
        let hasFDA = PermissionsService.hasFullDiskAccess()
        let helperStatus = appState.helperClient.currentStatus()
        appState.hasFullDiskAccess = hasFDA
        appState.helperStatus = helperStatus

        let environment = CleanupEnvironment(
            settings: settingsSnapshot,
            runningApps: runningApps,
            hasFullDiskAccess: hasFDA,
            helperStatus: helperStatus
        )

        activeScanTask = Task { [weak self] in
            guard let self else { return }
            do {
                let results = try await scanner.scan(
                    categories: CleanupCategoryID.allCases,
                    environment: environment
                ) { [weak self] update in
                    Task { @MainActor [weak self] in
                        guard let self, self.scanGeneration == generation else { return }
                        self.progressByCategory[update.categoryID] = update.phase
                    }
                }
                guard !Task.isCancelled, self.scanGeneration == generation else { return }
                self.categories = results
                let totalBytes = results.reduce(Int64(0)) { $0 + $1.totalBytes }
                let now = Date()
                appState.lastScanDate = now
                appState.lastScanJunkBytes = totalBytes
                appState.settings.saveLastScanStats(date: now, bytes: totalBytes)
                appState.diskCapacity = DiskSpaceService.startupVolumeCapacity()
                self.phase = .results

                if appState.pendingCleanupConfirmation {
                    appState.pendingCleanupConfirmation = false
                    if self.selectedBytes > 0 {
                        self.isConfirmationPresented = true
                    }
                }
            } catch is CancellationError {
                // cancelScan() or a newer scan already set the phase.
            } catch {
                guard self.scanGeneration == generation else { return }
                appState.pendingCleanupConfirmation = false
                self.errorMessage = error.localizedDescription
                self.phase = .empty
            }
        }
    }

    public func cancelScan(appState: AppState) {
        // Otherwise the next scan, started for another reason, would open the confirmation.
        appState.pendingCleanupConfirmation = false
        activeScanTask?.cancel()
        activeScanTask = nil
        scanGeneration += 1
        if categories.isEmpty {
            phase = .empty
        } else {
            phase = .results
        }
    }

    public func toggleCategory(_ categoryID: CleanupCategoryID, isSelected: Bool) {
        guard let index = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        guard !categories[index].accessState.isLocked else { return }
        for itemIndex in categories[index].items.indices {
            categories[index].items[itemIndex].isSelected = isSelected
        }
    }

    public func toggleItem(categoryID: CleanupCategoryID, itemID: String, isSelected: Bool) {
        guard let catIndex = categories.firstIndex(where: { $0.id == categoryID }),
              let itemIndex = categories[catIndex].items.firstIndex(where: { $0.id == itemID }) else {
            return
        }
        categories[catIndex].items[itemIndex].isSelected = isSelected
    }

    public func toggleExpansion(for categoryID: CleanupCategoryID) {
        if expandedCategoryIDs.contains(categoryID) {
            expandedCategoryIDs.remove(categoryID)
        } else {
            expandedCategoryIDs.insert(categoryID)
        }
    }

    public func requestCleanConfirmation() {
        guard !selectedItems.isEmpty else { return }
        isConfirmationPresented = true
    }

    public func executeClean(appState: AppState) {
        let itemsToClean = selectedItems
        guard !itemsToClean.isEmpty else { return }
        isConfirmationPresented = false
        errorMessage = nil
        phase = .cleaning

        let environment = CleanupEnvironment(
            settings: appState.settings.snapshot,
            runningApps: RunningAppSnapshot.current(),
            hasFullDiskAccess: appState.hasFullDiskAccess,
            helperStatus: appState.helperStatus
        )
        let dryRun = appState.isDryRun

        Task { [weak self] in
            guard let self else { return }
            do {
                let report = try await cleaner.clean(
                    items: itemsToClean,
                    environment: environment,
                    dryRun: dryRun
                )
                appState.diskCapacity = DiskSpaceService.startupVolumeCapacity()
                if !report.isDryRun {
                    appState.subtractCleanedBytes(report.freedBytes)
                }
                self.phase = .completed(report)
            } catch {
                self.errorMessage = error.localizedDescription
                self.phase = .results
            }
        }
    }

    public func resetToEmpty() {
        categories = []
        progressByCategory = [:]
        expandedCategoryIDs = []
        errorMessage = nil
        phase = .empty
    }
}
