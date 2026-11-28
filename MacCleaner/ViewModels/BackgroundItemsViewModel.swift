import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class BackgroundItemsViewModel {
    public enum Phase: Equatable {
        case idle
        case loading
        case ready
        case removing
    }

    public enum Filter: String, CaseIterable, Identifiable {
        case all
        case enabled
        case disabled
        case broken

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .all: return String(localized: "All")
            case .enabled: return String(localized: "Enabled")
            case .disabled: return String(localized: "Disabled")
            case .broken: return String(localized: "Broken")
            }
        }
    }

    public struct OwnerGroup: Identifiable {
        public var id: String { name }
        public let name: String
        public let appPath: String?
        public let items: [BackgroundItem]
    }

    public var phase: Phase = .idle
    public var items: [BackgroundItem] = []
    public var selectedIDs: Set<String> = []
    public var searchText = ""
    public var filter: Filter = .all
    public var isConfirmationPresented = false
    /// Items with an enable/disable request in flight.
    public var togglingIDs: Set<String> = []
    public var alertMessage: String?
    public var lastReport: StartupRemovalReport?

    private let service: BackgroundItemService
    private var scanGeneration = 0

    public init(helperClient: HelperClient) {
        service = BackgroundItemService(helperClient: helperClient)
    }

    public var isBusy: Bool {
        phase == .loading || phase == .removing
    }

    public var selectedItems: [BackgroundItem] {
        items.filter { selectedIDs.contains($0.id) }
    }

    public var brokenCount: Int {
        items.filter(\.isProgramMissing).count
    }

    public var groups: [OwnerGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = items.filter { item in
            switch filter {
            case .all: break
            case .enabled: guard item.isEnabled else { return false }
            case .disabled: guard !item.isEnabled else { return false }
            case .broken: guard item.isProgramMissing else { return false }
            }
            guard !query.isEmpty else { return true }
            return item.ownerName.localizedCaseInsensitiveContains(query)
                || item.label.localizedCaseInsensitiveContains(query)
                || (item.programPath?.localizedCaseInsensitiveContains(query) ?? false)
        }
        var order: [String] = []
        var byOwner: [String: [BackgroundItem]] = [:]
        for item in visible {
            if byOwner[item.ownerName] == nil { order.append(item.ownerName) }
            byOwner[item.ownerName, default: []].append(item)
        }
        return order.map { name in
            let members = byOwner[name] ?? []
            return OwnerGroup(name: name, appPath: members.compactMap(\.ownerAppPath).first, items: members)
        }
    }

    public func loadIfNeeded() {
        if phase == .idle { refresh() }
    }

    public func refresh() {
        guard phase != .removing else { return }
        scanGeneration += 1
        let generation = scanGeneration
        if items.isEmpty { phase = .loading }
        Task {
            let scanned = await Task.detached(priority: .userInitiated) {
                BackgroundItemScanner().scan()
            }.value
            guard generation == scanGeneration else { return }
            items = scanned
            selectedIDs.formIntersection(Set(scanned.map(\.id)))
            if phase != .removing { phase = .ready }
        }
    }

    public func toggleSelection(_ item: BackgroundItem, isSelected: Bool) {
        if isSelected {
            selectedIDs.insert(item.id)
        } else {
            selectedIDs.remove(item.id)
        }
    }

    public func setEnabled(_ item: BackgroundItem, enabled: Bool, isDryRun: Bool) {
        guard !togglingIDs.contains(item.id) else { return }
        togglingIDs.insert(item.id)
        Task {
            do {
                try await service.setEnabled(item, enabled: enabled, dryRun: isDryRun)
                if isDryRun {
                    alertMessage = String(localized: "Dry run: \(item.label) was not changed.")
                }
            } catch PrivilegedExecutionError.cancelled {
                // The user cancelled the password prompt; nothing changed.
            } catch {
                alertMessage = error.localizedDescription
            }
            togglingIDs.remove(item.id)
            refresh()
        }
    }

    public func requestRemoveConfirmation() {
        guard !selectedItems.isEmpty, !isBusy else { return }
        isConfirmationPresented = true
    }

    public func removeSelected(isDryRun: Bool) {
        let targets = selectedItems
        guard !targets.isEmpty else { return }
        isConfirmationPresented = false
        phase = .removing
        Task {
            do {
                let report = try await service.remove(targets, dryRun: isDryRun)
                lastReport = report
                selectedIDs.subtract(report.removedIDs)
                if !report.failures.isEmpty {
                    alertMessage = report.failures
                        .map { "\($0.name): \($0.reason)" }
                        .joined(separator: "\n")
                } else if isDryRun {
                    alertMessage = String(localized: "Dry run: \(report.removedIDs.count) item(s) would be removed. See the log for details.")
                }
            } catch {
                alertMessage = error.localizedDescription
            }
            phase = .ready
            refresh()
        }
    }
}
