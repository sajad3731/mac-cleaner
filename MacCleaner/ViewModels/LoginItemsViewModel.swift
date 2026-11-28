import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class LoginItemsViewModel {
    public enum Phase: Equatable {
        case idle
        case loading
        case ready
        /// macOS refused the Apple Event to System Events.
        case automationDenied
        case failed(String)
        case removing
    }

    public var phase: Phase = .idle
    public var items: [LoginItem] = []
    public var selectedIDs: Set<String> = []
    public var isConfirmationPresented = false
    public var alertMessage: String?

    private let service = LoginItemsService()
    private var loadGeneration = 0

    public init() {}

    public var isBusy: Bool {
        phase == .loading || phase == .removing
    }

    public var selectedItems: [LoginItem] {
        items.filter { selectedIDs.contains($0.id) }
    }

    public func loadIfNeeded() {
        if phase == .idle { refresh() }
    }

    public func refresh() {
        guard phase != .removing else { return }
        loadGeneration += 1
        let generation = loadGeneration
        phase = .loading
        Task {
            let result: Result<[LoginItem], Error>
            do {
                result = .success(try await service.list())
            } catch {
                result = .failure(error)
            }
            guard generation == loadGeneration else { return }
            switch result {
            case .success(let list):
                items = list
                selectedIDs.formIntersection(Set(list.map(\.id)))
                phase = .ready
            case .failure(StartupItemError.automationDenied):
                items = []
                phase = .automationDenied
            case .failure(let error):
                phase = .failed(error.localizedDescription)
            }
        }
    }

    public func toggleSelection(_ item: LoginItem, isSelected: Bool) {
        if isSelected {
            selectedIDs.insert(item.id)
        } else {
            selectedIDs.remove(item.id)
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
                selectedIDs.subtract(report.removedIDs)
                if !report.failures.isEmpty {
                    alertMessage = report.failures
                        .map { "\($0.name): \($0.reason)" }
                        .joined(separator: "\n")
                } else if isDryRun {
                    alertMessage = String(localized: "Dry run: \(report.removedIDs.count) login item(s) would be removed.")
                }
            } catch {
                alertMessage = error.localizedDescription
            }
            phase = .ready
            refresh()
        }
    }
}
