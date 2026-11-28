import AppKit
import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class AppUpdaterViewModel {
    public enum Phase: Equatable {
        case idle
        case checking(done: Int, total: Int)
        case ready
    }

    public var phase: Phase = .idle
    public var report: UpdateCheckReport?
    public var alertMessage: String?

    private let checker = AppUpdateChecker()
    private let inventory = AppInventory()

    public init() {}

    public var isBusy: Bool {
        if case .checking = phase { return true }
        return false
    }

    public func check() {
        guard !isBusy else { return }
        phase = .checking(done: 0, total: 0)
        Task {
            let apps = await inventory.discoverApplications()
            let candidates = apps.compactMap(UpdateCandidate.from)
            let progress: @Sendable (Int, Int) -> Void = { [weak self] done, total in
                Task { @MainActor in
                    if case .checking = self?.phase { self?.phase = .checking(done: done, total: total) }
                }
            }
            report = await checker.check(candidates, progress: progress)
            phase = .ready
        }
    }

    /// Sparkle apps update themselves: open the app so it can offer the update, and offer the download page too.
    public func update(_ update: AppUpdate) {
        switch update.source {
        case .appStore(let storeURL):
            NSWorkspace.shared.open(storeURL)
        case .sparkle:
            NSWorkspace.shared.openApplication(at: URL(filePath: update.appPath), configuration: NSWorkspace.OpenConfiguration())
        case .homebrew:
            copyHomebrewCommand(update)
        }
    }

    public func copyHomebrewCommand(_ update: AppUpdate) {
        guard let command = update.homebrewCommand else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        alertMessage = String(localized: "Copied “\(command)”. Paste it in Terminal to update.")
    }
}
