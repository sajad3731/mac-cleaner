import AppKit
import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class PrivacyViewModel {
    public enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case cleaning
    }

    public var phase: Phase = .idle
    public var sources: [PrivacySource] = []
    public var selectedItemIDs: Set<String> = []
    public var isConfirmationPresented = false
    public var alertMessage: String?

    private let cleaner = PrivacyCleaner()
    private var scanGeneration = 0
    private var hasScannedOnce = false
    @ObservationIgnored private var launchObserver: NSObjectProtocol?
    @ObservationIgnored private var quitObserver: NSObjectProtocol?

    public init() {
        // Browsers opening or quitting change which items can be cleaned.
        let center = NSWorkspace.shared.notificationCenter
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.refreshRunningState() }
        }
        launchObserver = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: handler)
        quitObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main, using: handler)
    }

    public var isBusy: Bool {
        phase == .scanning || phase == .cleaning
    }

    public var allItems: [PrivacyItem] {
        sources.flatMap(\.items)
    }

    /// Selected items that can be cleaned now: their browser is closed and the files are readable.
    public var selectedItems: [PrivacyItem] {
        sources.filter { !$0.isRunning }
            .flatMap(\.items)
            .filter { selectedItemIDs.contains($0.id) && !$0.paths.isEmpty }
    }

    public var hasProtectedItems: Bool {
        allItems.contains(where: \.needsFullDiskAccess)
    }

    public func isSelectable(_ item: PrivacyItem, in source: PrivacySource) -> Bool {
        !source.isRunning && !item.paths.isEmpty
    }

    public func setSelected(_ item: PrivacyItem, _ isSelected: Bool) {
        if isSelected {
            selectedItemIDs.insert(item.id)
        } else {
            selectedItemIDs.remove(item.id)
        }
    }

    public func scanIfNeeded() {
        if phase == .idle { scan() }
    }

    public func scan() {
        guard phase != .cleaning else { return }
        scanGeneration += 1
        let generation = scanGeneration
        phase = .scanning
        let running = Self.runningBundleIDs()
        Task {
            let scanned = await Task.detached(priority: .userInitiated) {
                PrivacyScanner.scan(runningBundleIDs: running)
            }.value
            guard generation == scanGeneration else { return }
            sources = scanned
            let ids = Set(scanned.flatMap(\.items).map(\.id))
            // Nothing is selected by default: cookies and history are personal choices.
            selectedItemIDs.formIntersection(ids)
            hasScannedOnce = true
            phase = .ready
        }
    }

    public func quit(_ source: PrivacySource) {
        guard let bundleID = source.bundleIdentifier else { return }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            app.terminate()
        }
    }

    public func requestCleanConfirmation() {
        guard !selectedItems.isEmpty, !isBusy else { return }
        isConfirmationPresented = true
    }

    public func cleanSelected(isDryRun: Bool) {
        let targets = selectedItems
        guard !targets.isEmpty else { return }
        isConfirmationPresented = false
        // Safari data is protected: without Full Disk Access every delete fails with "Operation not permitted".
        if !isDryRun, targets.contains(where: { $0.sourceID == "safari" }), !PermissionsService.hasFullDiskAccess() {
            alertMessage = String(localized: "Cleaning Safari data needs Full Disk Access. Grant it to Mac Cleaner in System Settings → Privacy & Security → Full Disk Access, then reopen the app.")
            return
        }
        phase = .cleaning
        let currentSources = sources
        let running = Self.runningBundleIDs()
        Task {
            do {
                let report = try await cleaner.clean(items: targets, sources: currentSources, runningBundleIDs: running, dryRun: isDryRun)
                selectedItemIDs.subtract(report.removedItemIDs)
                alertMessage = Self.summary(of: report)
            } catch {
                alertMessage = error.localizedDescription
            }
            phase = .ready
            scan()
        }
    }

    private func refreshRunningState() {
        guard hasScannedOnce, phase == .ready else { return }
        let running = Self.runningBundleIDs()
        let changed = sources.contains { source in
            guard let id = source.bundleIdentifier else { return false }
            return source.isRunning != running.contains(id)
        }
        if changed { scan() }
    }

    private static func runningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    private static func summary(of report: PrivacyCleanReport) -> String {
        var text = report.isDryRun
            ? String(localized: "Dry run: \(report.removedItemIDs.count) item(s) would be cleaned.")
            : String(localized: "Cleaned \(report.removedItemIDs.count) item(s).")
        if !report.skipped.isEmpty {
            let lines = report.skipped.prefix(8).map { "• \(($0.path as NSString).lastPathComponent): \($0.reason)" }
            text += "\n\n" + lines.joined(separator: "\n")
        }
        return text
    }
}
