import AppKit
import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class UninstallerViewModel {
    public enum Phase: Equatable {
        case idle
        case loading
        case ready
        case uninstalling
        case completed(UninstallReport)
    }

    public struct RunningPromptRequest: Identifiable {
        public let id = UUID()
        public let app: InstalledApp
        public let isForcePhase: Bool
        private let continuation: CheckedContinuation<RunningAppAction, Never>

        init(
            app: InstalledApp,
            isForcePhase: Bool,
            continuation: CheckedContinuation<RunningAppAction, Never>
        ) {
            self.app = app
            self.isForcePhase = isForcePhase
            self.continuation = continuation
        }

        public func resolve(_ action: RunningAppAction) {
            continuation.resume(returning: action)
        }
    }

    public var phase: Phase = .idle
    public var apps: [InstalledApp] = []
    /// Apps already deleted without their leftovers; only the leftovers can be removed.
    public var removedApps: [InstalledApp] = []
    public var isFindingRemovedApps = false
    public var selectedAppIDs: Set<String> = []
    public var leftoversByAppID: [String: [LeftoverItem]] = [:]
    public var searchText = ""
    public var sortOrder: AppSortOrder = .name
    public var isConfirmationPresented = false
    public var runningPrompt: RunningPromptRequest?
    public var infoAlertMessage: String?

    private let inventory = AppInventory()
    private let receiptProvider = CachedPackageReceiptProvider()
    private let leftoverFinder: LeftoverFinder
    private let removedAppFinder = RemovedAppFinder()
    private let uninstallerService = UninstallerService()
    /// Leftover scans in flight, by app ID. Uninstall waits for them: a plan built while a scan
    /// is still running would move the app to the Trash without any of its leftovers.
    private var leftoverTasks: [String: Task<Void, Never>] = [:]
    /// The newest leftover scan per app; only it may publish results.
    private var leftoverTokens: [String: UUID] = [:]
    /// Plans of the last uninstall run, for Retry Failed Items.
    private var lastPlans: [UninstallSelectionPlan] = []
    private var inventoryGeneration = 0

    public init() {
        leftoverFinder = LeftoverFinder(packageReceiptProvider: receiptProvider)
    }

    /// True while leftovers of a selected app are still being looked up.
    public var isFindingLeftovers: Bool {
        selectedAppIDs.contains { leftoverTasks[$0] != nil }
    }

    public func isFindingLeftovers(for appID: String) -> Bool {
        leftoverTasks[appID] != nil
    }

    public var filteredAndSortedApps: [InstalledApp] {
        filteredAndSorted(apps)
    }

    public var filteredAndSortedRemovedApps: [InstalledApp] {
        filteredAndSorted(removedApps)
    }

    private func filteredAndSorted(_ list: [InstalledApp]) -> [InstalledApp] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [InstalledApp]
        if query.isEmpty {
            filtered = list
        } else {
            filtered = list.filter { app in
                app.name.localizedCaseInsensitiveContains(query)
                    || (app.bundleIdentifier?.localizedCaseInsensitiveContains(query) ?? false)
            }
        }

        return filtered.sorted { lhs, rhs in
            switch sortOrder {
            case .name:
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .size:
                let lhsTotal = totalSizeForDisplay(app: lhs)
                let rhsTotal = totalSizeForDisplay(app: rhs)
                if lhsTotal != rhsTotal { return lhsTotal > rhsTotal }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .lastUsed:
                let lhsDate = lhs.lastUsedDate ?? .distantPast
                let rhsDate = rhs.lastUsedDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    public var selectedApps: [InstalledApp] {
        (apps + removedApps).filter { selectedAppIDs.contains($0.id) }
    }

    public var totalSelectedBytes: Int64 {
        var total: Int64 = 0
        for app in selectedApps {
            total += app.bundleSizeBytes
            let leftovers = leftoversByAppID[app.id] ?? []
            total += leftovers.filter(\.isSelected).reduce(0) { $0 + $1.sizeBytes }
        }
        return total
    }

    /// True when the run needs administrator rights: a root-owned app bundle or a checked root-owned leftover.
    public var hasSelectedRootItems: Bool {
        selectedApps.contains { app in
            app.requiresAdminToRemove
                || (leftoversByAppID[app.id] ?? []).contains { $0.isSelected && $0.requiresHelper }
        }
    }

    public func totalSizeForDisplay(app: InstalledApp) -> Int64 {
        let leftoverBytes = (leftoversByAppID[app.id] ?? [])
            .filter(\.isSelected)
            .reduce(Int64(0)) { $0 + $1.sizeBytes }
        return app.bundleSizeBytes + leftoverBytes
    }

    public func loadInventoryIfNeeded() {
        if phase == .idle {
            refreshInventory()
        }
    }

    public func refreshInventory() {
        phase = .loading
        inventoryGeneration += 1
        let generation = inventoryGeneration
        receiptProvider.invalidate()
        Task { [weak self] in
            guard let self else { return }
            let discovered = await inventory.discoverApplications()
            // A newer refresh started meanwhile; its result wins.
            guard generation == self.inventoryGeneration else { return }
            self.apps = discovered

            let validIDs = Set(discovered.map(\.id))
            // Removed apps are found again below; their selection survives until then.
            let removedIDs = Set(self.removedApps.map(\.id))
            self.selectedAppIDs = self.selectedAppIDs.filter { validIDs.contains($0) || removedIDs.contains($0) }
            for appID in self.leftoversByAppID.keys where !validIDs.contains(appID) && !removedIDs.contains(appID) {
                self.leftoversByAppID.removeValue(forKey: appID)
            }

            // Recompute leftovers for any currently selected apps.
            for app in discovered where self.selectedAppIDs.contains(app.id) {
                self.computeLeftovers(for: app)
            }
            self.phase = .ready
            self.findRemovedApps(installed: discovered, generation: generation)
        }
    }

    /// Looks for deleted apps' leftovers after the installed list is shown, and keeps only
    /// removed apps that still left something behind.
    private func findRemovedApps(installed: [InstalledApp], generation: Int) {
        isFindingRemovedApps = true
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let finder = removedAppFinder
        let leftovers = leftoverFinder
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                finder.findRemovedApps(installedApps: installed, runningBundleIdentifiers: running)
                    .compactMap { app -> (app: InstalledApp, leftovers: [LeftoverItem])? in
                        let items = leftovers.findLeftovers(for: app, allInstalledApps: installed)
                        return items.isEmpty ? nil : (app, items)
                    }
            }.value
            guard let self, generation == self.inventoryGeneration else { return }
            self.removedApps = found.map(\.app)
            for entry in found {
                self.leftoversByAppID[entry.app.id] = entry.leftovers
            }
            let validIDs = Set(self.apps.map(\.id) + self.removedApps.map(\.id))
            self.selectedAppIDs.formIntersection(validIDs)
            self.isFindingRemovedApps = false
        }
    }

    public func toggleAppSelection(_ app: InstalledApp, isSelected: Bool) {
        if isSelected {
            selectedAppIDs.insert(app.id)
            if leftoversByAppID[app.id] == nil {
                computeLeftovers(for: app)
            }
        } else {
            selectedAppIDs.remove(app.id)
        }
    }

    public func toggleLeftover(appID: String, leftoverID: String, isSelected: Bool) {
        guard var list = leftoversByAppID[appID],
              let idx = list.firstIndex(where: { $0.id == leftoverID }) else {
            return
        }
        list[idx].isSelected = isSelected
        leftoversByAppID[appID] = list
    }

    public func handleDroppedAppURLs(_ urls: [URL]) {
        let appURLs = urls.filter { $0.pathExtension.lowercased() == "app" }
        guard !appURLs.isEmpty else { return }
        let inventory = inventory
        Task { [weak self] in
            for url in appURLs {
                // Measures the whole bundle, which takes seconds for large apps: keep it off the main thread.
                let inspected = await Task.detached(priority: .userInitiated) {
                    inventory.inspectApplication(at: url)
                }.value
                self?.addDroppedApp(inspected, url: url)
            }
        }
    }

    private func addDroppedApp(_ inspected: InstalledApp?, url: URL) {
        guard let inspected else {
            infoAlertMessage = String(
                localized: "\(url.lastPathComponent) cannot be uninstalled because it is a protected Apple system application or Mac Cleaner itself."
            )
            return
        }
        if !apps.contains(where: { $0.id == inspected.id }) {
            apps.append(inspected)
            apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        selectedAppIDs.insert(inspected.id)
        computeLeftovers(for: inspected)
        switch phase {
        case .idle, .completed:
            phase = .ready
        case .loading, .ready, .uninstalling:
            break
        }
    }

    public func requestUninstallConfirmation() {
        guard !selectedApps.isEmpty else { return }
        isConfirmationPresented = true
    }

    public func executeUninstall(appState: AppState) {
        guard !selectedApps.isEmpty else { return }

        isConfirmationPresented = false
        phase = .uninstalling

        Task { [weak self] in
            guard let self else { return }
            // Never build a plan from a half-finished leftover scan.
            for appID in self.selectedAppIDs {
                // A superseded scan returns early while its replacement still runs; wait for the last one.
                while let pending = self.leftoverTasks[appID] {
                    await pending.value
                }
            }
            let plans = self.selectedApps.map { app in
                UninstallSelectionPlan(app: app, leftovers: self.leftoversByAppID[app.id] ?? [])
            }
            await self.runUninstall(plans: plans, appState: appState)
        }
    }

    /// Runs the last uninstall again for the items that failed. The app bundle may already be
    /// in the Trash (it is then skipped), so this is the only way to reach its leftovers, such as
    /// a data container that needed Full Disk Access.
    public func retryFailedItems(of report: UninstallReport, appState: AppState) {
        let failedPaths = Set(report.failedItems.map(\.path))
        guard !failedPaths.isEmpty else { return }
        let plans = lastPlans.compactMap { plan -> UninstallSelectionPlan? in
            let leftovers = plan.leftovers.map { leftover in
                var copy = leftover
                copy.isSelected = failedPaths.contains(leftover.path)
                return copy
            }
            guard failedPaths.contains(plan.app.bundleURL.path) || leftovers.contains(where: \.isSelected) else {
                return nil
            }
            return UninstallSelectionPlan(app: plan.app, leftovers: leftovers)
        }
        guard !plans.isEmpty else { return }
        appState.refreshSystemState()
        phase = .uninstalling
        Task { [weak self] in
            await self?.runUninstall(plans: plans, appState: appState)
        }
    }

    /// Selected leftovers that macOS only lets Mac Cleaner move with Full Disk Access.
    public var selectedProtectedContainerCount: Int {
        selectedApps.reduce(0) { total, app in
            total + (leftoversByAppID[app.id] ?? []).count { $0.isSelected && $0.needsFullDiskAccess }
        }
    }

    private func runUninstall(plans: [UninstallSelectionPlan], appState: AppState) async {
        guard !plans.isEmpty else {
            phase = .ready
            return
        }
        lastPlans = plans
        let dryRun = appState.isDryRun
        let extraAppRoots = Array(Set(
            plans.map { $0.app.bundleURL.deletingLastPathComponent().path }
                + ["/Applications", "\(NSHomeDirectory())/Applications"]
        ))
        do {
            let report = try await uninstallerService.uninstall(
                plans: plans,
                allowedApplicationRoots: extraAppRoots,
                dryRun: dryRun
            ) { [weak self] app, isForcePhase in
                guard let self else { return .skip }
                return await self.askUserAboutRunningApp(app, isForcePhase: isForcePhase)
            }

            if !dryRun {
                receiptProvider.invalidate()
                reconcileWithDisk(after: plans.map(\.app))
            }
            appState.diskCapacity = DiskSpaceService.startupVolumeCapacity()
            phase = .completed(report)
        } catch {
            infoAlertMessage = error.localizedDescription
            phase = .ready
        }
    }

    /// Leaves the results screen and reloads the list from disk, so an app only shows up
    /// again when its bundle really is still installed.
    public func finishResults() {
        phase = .ready
        refreshInventory()
    }

    /// Drops apps whose bundle is gone and rescans leftovers of the ones still on disk,
    /// based on the file system rather than on what the report claims.
    private func reconcileWithDisk(after processedApps: [InstalledApp]) {
        for app in processedApps {
            if FileManager.default.fileExists(atPath: app.bundleURL.path) {
                if selectedAppIDs.contains(app.id) {
                    computeLeftovers(for: app)
                }
            } else {
                apps.removeAll { $0.id == app.id }
                removedApps.removeAll { $0.id == app.id }
                selectedAppIDs.remove(app.id)
                leftoversByAppID.removeValue(forKey: app.id)
            }
        }
    }

    private func askUserAboutRunningApp(_ app: InstalledApp, isForcePhase: Bool) async -> RunningAppAction {
        await withCheckedContinuation { continuation in
            self.runningPrompt = RunningPromptRequest(
                app: app,
                isForcePhase: isForcePhase,
                continuation: continuation
            )
        }
    }

    private func computeLeftovers(for app: InstalledApp) {
        let allAppsSnapshot = apps
        let finder = leftoverFinder
        leftoverTasks[app.id]?.cancel()
        let token = UUID()
        leftoverTokens[app.id] = token
        leftoverTasks[app.id] = Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) {
                finder.findLeftovers(for: app, allInstalledApps: allAppsSnapshot)
            }.value
            // Only the newest scan for this app may publish; an older one finishing late
            // would overwrite fresher results.
            guard let self, self.leftoverTokens[app.id] == token else { return }
            self.leftoversByAppID[app.id] = found
            self.leftoverTasks[app.id] = nil
            self.leftoverTokens[app.id] = nil
        }
    }
}
