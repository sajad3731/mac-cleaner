import AppKit
import Foundation
import MacCleanerCore
import Observation

@MainActor
@Observable
public final class AppPermissionsViewModel {
    public enum Phase: Equatable {
        case idle
        case loading
        case ready
        case needsFullDiskAccess
        case failed(String)
        case resetting
    }

    public enum Filter: String, CaseIterable, Identifiable {
        case all
        case allowed
        case denied

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .all: return String(localized: "All")
            case .allowed: return String(localized: "Allowed")
            case .denied: return String(localized: "Denied")
            }
        }
    }

    public struct ServiceGroup: Identifiable {
        public var id: String { service }
        public let service: String
        public let info: PermissionServiceInfo
        public let grants: [PermissionGrant]
    }

    public var phase: Phase = .idle
    public var grants: [PermissionGrant] = []
    public var selectedIDs: Set<String> = []
    public var searchText = ""
    public var filter: Filter = .all
    public var isConfirmationPresented = false
    public var alertMessage: String?

    private let resetService = PermissionResetService()
    private var loadGeneration = 0
    @ObservationIgnored private var appInfoCache: [String: (name: String, path: String?)] = [:]

    public init() {}

    public var isBusy: Bool {
        phase == .loading || phase == .resetting
    }

    public var selectedGrants: [PermissionGrant] {
        grants.filter { selectedIDs.contains($0.id) && $0.canReset }
    }

    public var groups: [ServiceGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = grants.filter { grant in
            switch filter {
            case .all: break
            case .allowed: guard grant.access == .allowed || grant.access == .limited else { return false }
            case .denied: guard grant.access == .denied else { return false }
            }
            guard !query.isEmpty else { return true }
            return displayName(for: grant).localizedCaseInsensitiveContains(query)
                || grant.client.localizedCaseInsensitiveContains(query)
                || grant.info.title.localizedCaseInsensitiveContains(query)
        }
        let byService = Dictionary(grouping: visible, by: \.service)
        return byService.map { service, members in
            ServiceGroup(
                service: service,
                info: PermissionServiceInfo.forService(service),
                grants: members.sorted { displayName(for: $0).localizedCaseInsensitiveCompare(displayName(for: $1)) == .orderedAscending }
            )
        }
        .sorted { $0.info.title.localizedCaseInsensitiveCompare($1.info.title) == .orderedAscending }
    }

    public func displayName(for grant: PermissionGrant) -> String {
        appInfo(for: grant.client, isPath: grant.clientIsPath).name
    }

    public func appPath(for grant: PermissionGrant) -> String? {
        appInfo(for: grant.client, isPath: grant.clientIsPath).path
    }

    public func targetName(for grant: PermissionGrant) -> String? {
        grant.target.map { appInfo(for: $0, isPath: $0.hasPrefix("/")).name }
    }

    private func appInfo(for client: String, isPath: Bool) -> (name: String, path: String?) {
        if let cached = appInfoCache[client] { return cached }
        let result: (name: String, path: String?)
        if isPath {
            let app = BackgroundItemScanner.enclosingAppBundle(of: client)
            result = (app.map { FileManager.default.displayName(atPath: $0).replacingOccurrences(of: ".app", with: "") }
                      ?? (client as NSString).lastPathComponent, app ?? client)
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: client) {
            result = (FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""), url.path)
        } else {
            result = (client, nil)
        }
        appInfoCache[client] = result
        return result
    }

    public func setSelected(_ grant: PermissionGrant, _ isSelected: Bool) {
        if isSelected {
            selectedIDs.insert(grant.id)
        } else {
            selectedIDs.remove(grant.id)
        }
    }

    public func loadIfNeeded() {
        if phase == .idle { refresh() }
    }

    public func refresh() {
        guard phase != .resetting else { return }
        loadGeneration += 1
        let generation = loadGeneration
        if grants.isEmpty { phase = .loading }
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<[PermissionGrant], Error> in
                Result { try PermissionsReader.readAll() }
            }.value
            guard generation == loadGeneration else { return }
            switch result {
            case .success(let list):
                grants = list
                selectedIDs.formIntersection(Set(list.map(\.id)))
                phase = .ready
            case .failure(PermissionReadError.needsFullDiskAccess):
                grants = []
                phase = .needsFullDiskAccess
            case .failure(let error):
                phase = .failed(error.localizedDescription)
            }
        }
    }

    public func requestResetConfirmation() {
        guard !selectedGrants.isEmpty, !isBusy else { return }
        isConfirmationPresented = true
    }

    public func resetSelected(isDryRun: Bool) {
        let targets = selectedGrants
        guard !targets.isEmpty else { return }
        isConfirmationPresented = false
        phase = .resetting
        Task {
            do {
                let report = try await resetService.reset(targets, dryRun: isDryRun)
                selectedIDs.subtract(report.removedIDs)
                if !report.failures.isEmpty {
                    alertMessage = report.failures.map { "\($0.name): \($0.reason)" }.joined(separator: "\n")
                } else if isDryRun {
                    alertMessage = String(localized: "Dry run: \(report.removedIDs.count) permission(s) would be reset.")
                }
            } catch PrivilegedExecutionError.cancelled {
                // Password prompt cancelled; nothing changed.
            } catch {
                alertMessage = error.localizedDescription
            }
            phase = .ready
            refresh()
        }
    }
}
