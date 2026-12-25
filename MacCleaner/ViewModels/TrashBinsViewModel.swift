import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class TrashBinsViewModel {
    public enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case emptying
    }

    public var phase: Phase = .idle
    public var bins: [TrashBin] = []
    public var selectedItemIDs: Set<String> = []
    public var expandedBinIDs: Set<String> = []
    public var isConfirmationPresented = false
    public var lastReport: CleanupReport?
    public var alertMessage: String?

    private let cleaner = Cleaner()
    private var scanGeneration = 0

    public init() {}

    public var isBusy: Bool {
        phase == .scanning || phase == .emptying
    }

    public var allItems: [CleanupItem] {
        bins.flatMap(\.items)
    }

    public var selectedItems: [CleanupItem] {
        allItems.filter { selectedItemIDs.contains($0.id) }
    }

    public var selectedBytes: Int64 {
        selectedItems.reduce(0) { $0 + $1.sizeBytes }
    }

    public var totalBytes: Int64 {
        bins.reduce(0) { $0 + $1.totalBytes }
    }

    public var hasUnreadableBin: Bool {
        bins.contains { !$0.isReadable }
    }

    public func selectionState(of bin: TrashBin) -> Bool? {
        guard !bin.items.isEmpty else { return false }
        let selected = bin.items.count { selectedItemIDs.contains($0.id) }
        if selected == 0 { return false }
        if selected == bin.items.count { return true }
        return nil
    }

    public func setBinSelected(_ bin: TrashBin, _ isSelected: Bool) {
        let ids = Set(bin.items.map(\.id))
        if isSelected {
            selectedItemIDs.formUnion(ids)
        } else {
            selectedItemIDs.subtract(ids)
        }
    }

    public func setItemSelected(_ item: CleanupItem, _ isSelected: Bool) {
        if isSelected {
            selectedItemIDs.insert(item.id)
        } else {
            selectedItemIDs.remove(item.id)
        }
    }

    public func toggleExpanded(_ bin: TrashBin) {
        if expandedBinIDs.contains(bin.id) {
            expandedBinIDs.remove(bin.id)
        } else {
            expandedBinIDs.insert(bin.id)
        }
    }

    public func scanIfNeeded(appState: AppState) {
        if phase == .idle { scan(appState: appState) }
    }

    public func scan(appState: AppState) {
        guard phase != .emptying else { return }
        scanGeneration += 1
        let generation = scanGeneration
        phase = .scanning
        let environment = Self.environment(appState: appState)
        Task {
            let scanned = await Task.detached(priority: .userInitiated) {
                TrashBinScanner.scan(environment: environment)
            }.value
            guard generation == scanGeneration else { return }
            let previousIDs = Set(allItems.map(\.id))
            bins = scanned
            // New items start selected; items the user unchecked stay unchecked.
            let currentIDs = Set(scanned.flatMap(\.items).map(\.id))
            selectedItemIDs = selectedItemIDs.intersection(currentIDs).union(currentIDs.subtracting(previousIDs))
            phase = .ready
        }
    }

    public func requestEmptyConfirmation() {
        guard !selectedItems.isEmpty, !isBusy else { return }
        isConfirmationPresented = true
    }

    public func emptySelected(appState: AppState) {
        let targets = selectedItems.map { item -> CleanupItem in
            var copy = item
            copy.isSelected = true
            return copy
        }
        guard !targets.isEmpty else { return }
        isConfirmationPresented = false
        phase = .emptying
        let environment = Self.environment(appState: appState)
        let isDryRun = appState.isDryRun
        Task {
            do {
                let report = try await cleaner.clean(items: targets, environment: environment, dryRun: isDryRun)
                lastReport = report
                alertMessage = Self.summary(of: report)
            } catch {
                alertMessage = error.localizedDescription
            }
            phase = .ready
            appState.diskCapacity = DiskSpaceService.startupVolumeCapacity()
            scan(appState: appState)
        }
    }

    private static func environment(appState: AppState) -> CleanupEnvironment {
        CleanupEnvironment(
            settings: appState.settings.snapshot,
            // Trash rules never look at running apps; listing every process here would only cost time.
            runningApps: RunningAppSnapshot(),
            hasFullDiskAccess: appState.hasFullDiskAccess,
            helperStatus: appState.helperStatus
        )
    }

    private static func summary(of report: CleanupReport) -> String {
        let size = report.freedBytes.formatted(.byteCount(style: .file))
        var text = report.isDryRun
            ? String(localized: "Dry run: \(report.emptiedTrashCount) item(s), \(size), would be deleted.")
            : String(localized: "Deleted \(report.emptiedTrashCount) item(s) and freed \(size).")
        if !report.skippedItems.isEmpty {
            let lines = report.skippedItems.prefix(8).map { "• \(($0.path as NSString).lastPathComponent): \($0.reason)" }
            text += "\n\n" + String(localized: "\(report.skippedItems.count) item(s) could not be deleted:") + "\n" + lines.joined(separator: "\n")
            if report.skippedItems.count > 8 {
                text += "\n…"
            }
        }
        return text
    }
}
