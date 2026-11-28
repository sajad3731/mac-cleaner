import AppKit
import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class PerformanceViewModel {
    public enum SortOrder: String, CaseIterable, Identifiable {
        case cpu
        case memory

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .cpu: return String(localized: "CPU")
            case .memory: return String(localized: "Memory")
            }
        }
    }

    public struct QuitRequest: Identifiable {
        public var id: pid_t { process.pid }
        public let process: ProcessUsage
        public let force: Bool
    }

    public var snapshot: PerformanceSnapshot?
    public var sortOrder: SortOrder = .cpu
    public var quitRequest: QuitRequest?
    public var alertMessage: String?
    /// Memory in use before Free Up RAM, to show what it freed.
    public var memoryBeforeFreeing: UInt64?
    public var freedMemoryBytes: Int64?

    @ObservationIgnored private let monitor = PerformanceMonitor()
    @ObservationIgnored private var samplingTask: Task<Void, Never>?

    public init() {}

    public var topProcesses: [ProcessUsage] {
        guard let processes = snapshot?.processes else { return [] }
        let sorted: [ProcessUsage]
        switch sortOrder {
        case .cpu: sorted = processes.sorted { ($0.cpuFraction, $0.memoryBytes) > ($1.cpuFraction, $1.memoryBytes) }
        case .memory: sorted = processes.sorted { $0.memoryBytes > $1.memoryBytes }
        }
        return Array(sorted.prefix(15))
    }

    /// Samples every two seconds while the section is on screen.
    public func startSampling() {
        guard samplingTask == nil else { return }
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sampleOnce()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    public func stopSampling() {
        samplingTask?.cancel()
        samplingTask = nil
    }

    public func sampleOnce() async {
        let apps = Self.appInfo()
        let monitor = monitor
        let result = await Task.detached(priority: .utility) {
            monitor.sample(appInfo: apps)
        }.value
        snapshot = result
    }

    public func requestQuit(_ process: ProcessUsage, force: Bool) {
        guard process.canQuit else { return }
        quitRequest = QuitRequest(process: process, force: force)
    }

    public func confirmQuit() {
        guard let request = quitRequest else { return }
        quitRequest = nil
        if !PerformanceMonitor.quit(request.process, force: request.force) {
            alertMessage = String(localized: "\(request.process.name) did not quit.")
        }
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            await sampleOnce()
        }
    }

    public func freeMemory(maintenance: MaintenanceViewModel, isDryRun: Bool) {
        freedMemoryBytes = nil
        memoryBeforeFreeing = snapshot?.memory.usedBytes
        maintenance.run([.freeMemory], isDryRun: isDryRun) { [weak self] results in
            guard let self else { return }
            Task {
                await self.sampleOnce()
                let failed = results.first { !$0.succeeded }
                if let failed {
                    self.alertMessage = failed.output.isEmpty ? String(localized: "Free Up RAM did not finish.") : failed.output
                } else if let before = self.memoryBeforeFreeing, let after = self.snapshot?.memory.usedBytes, !isDryRun {
                    self.freedMemoryBytes = Int64(before) - Int64(after)
                } else if isDryRun {
                    self.alertMessage = String(localized: "Dry run: purge was not run.")
                }
                maintenance.finishResults()
            }
        }
    }

    private static func appInfo() -> [pid_t: (name: String, path: String?, isRegular: Bool)] {
        var map: [pid_t: (name: String, path: String?, isRegular: Bool)] = [:]
        for app in NSWorkspace.shared.runningApplications {
            map[app.processIdentifier] = (
                app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "",
                app.bundleURL?.path,
                app.activationPolicy == .regular
            )
        }
        return map
    }
}
