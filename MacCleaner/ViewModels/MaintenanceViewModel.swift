import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class MaintenanceViewModel {
    public enum Phase: Equatable {
        case ready
        case running(Set<MaintenanceTaskID>)
        case finished([MaintenanceResult])
    }

    public var phase: Phase = .ready
    public var selectedIDs: Set<MaintenanceTaskID>
    public var isConfirmationPresented = false
    public var alertMessage: String?
    public private(set) var lastRunDates: [MaintenanceTaskID: Date] = [:]

    private let runner = MaintenanceRunner()
    private let defaults: UserDefaults
    private static let lastRunKeyPrefix = "maintenance.lastRun."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedIDs = Set(MaintenanceTask.all.filter(\.isRecommended).map(\.taskID))
        for task in MaintenanceTask.all {
            if let date = defaults.object(forKey: Self.lastRunKeyPrefix + task.taskID.rawValue) as? Date {
                lastRunDates[task.taskID] = date
            }
        }
    }

    public var isBusy: Bool {
        if case .running = phase { return true }
        return false
    }

    public var selectedTasks: [MaintenanceTask] {
        MaintenanceTask.all.filter { selectedIDs.contains($0.taskID) }
    }

    public func isRunning(_ id: MaintenanceTaskID) -> Bool {
        if case .running(let ids) = phase { return ids.contains(id) }
        return false
    }

    public func setSelected(_ id: MaintenanceTaskID, _ isSelected: Bool) {
        if isSelected {
            selectedIDs.insert(id)
        } else {
            selectedIDs.remove(id)
        }
    }

    public func requestRunConfirmation() {
        guard !selectedIDs.isEmpty, !isBusy else { return }
        isConfirmationPresented = true
    }

    public func runSelected(isDryRun: Bool) {
        isConfirmationPresented = false
        run(selectedIDs, isDryRun: isDryRun)
    }

    /// Also used by Performance for Free Up RAM.
    public func run(_ ids: Set<MaintenanceTaskID>, isDryRun: Bool, onFinish: (@MainActor ([MaintenanceResult]) -> Void)? = nil) {
        guard !ids.isEmpty, !isBusy else { return }
        phase = .running(ids)
        Task {
            do {
                let results = try await runner.run(ids, dryRun: isDryRun)
                if !isDryRun {
                    let now = Date()
                    for result in results where result.succeeded {
                        lastRunDates[result.taskID] = now
                        defaults.set(now, forKey: Self.lastRunKeyPrefix + result.taskID.rawValue)
                    }
                }
                phase = .finished(results)
                onFinish?(results)
            } catch {
                phase = .ready
                alertMessage = error.localizedDescription
            }
        }
    }

    public func finishResults() {
        phase = .ready
    }
}
