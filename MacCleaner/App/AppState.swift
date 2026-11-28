import AppKit
import Foundation
import MacCleanerCore
import Observation
import SwiftUI

/// Sidebar headings, in display order.
public enum SidebarGroup: String, CaseIterable, Identifiable, Sendable {
    case cleanup
    case applications

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cleanup: return String(localized: "Cleanup")
        case .applications: return String(localized: "Applications")
        }
    }

    public var sections: [SidebarSection] {
        SidebarSection.allCases.filter { $0.group == self }
    }
}

public enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case cleanup
    case trashBins
    case uninstaller
    case loginItems
    case backgroundItems

    public var id: String { rawValue }

    public var group: SidebarGroup {
        switch self {
        case .cleanup, .trashBins: return .cleanup
        case .uninstaller, .loginItems, .backgroundItems: return .applications
        }
    }

    public var title: String {
        switch self {
        case .cleanup: return String(localized: "Cleanup")
        case .trashBins: return String(localized: "Trash Bins")
        case .uninstaller: return String(localized: "Uninstaller")
        case .loginItems: return String(localized: "Login Items")
        case .backgroundItems: return String(localized: "Background Items")
        }
    }

    public var systemImage: String {
        switch self {
        case .cleanup: return "sparkles"
        case .trashBins: return "trash"
        case .uninstaller: return "shippingbox"
        case .loginItems: return "person.badge.key"
        case .backgroundItems: return "gearshape.2"
        }
    }
}

@MainActor
@Observable
public final class AppState {
    public var selectedSection: SidebarSection = .cleanup
    public var diskCapacity: DiskCapacityInfo?
    public var lastScanDate: Date?
    public var lastScanJunkBytes: Int64?

    public let isDryRun: Bool
    public let settings: AppSettingsStore
    public let helperClient: HelperClient
    public let cleanupViewModel = CleanupViewModel()
    public let uninstallerViewModel = UninstallerViewModel()
    public let trashBinsViewModel = TrashBinsViewModel()
    public let loginItemsViewModel = LoginItemsViewModel()
    public let backgroundItemsViewModel: BackgroundItemsViewModel

    public var hasFullDiskAccess: Bool
    public var showFDAOnboardingSheet = false
    public var helperStatus: HelperStatus
    public var launchAtLoginEnabled: Bool
    public var helperErrorMessage: String?

    public var pendingCleanupScan = false
    public var pendingCleanupConfirmation = false
    public var pendingUninstallerRefresh = false
    public var pendingCleanOrUninstallTrigger = false
    public var pendingSearchFocus = false
    public var searchFocusRequestID = UUID()
    public var pendingDroppedAppURLs: [URL] = []

    public var isAnyModalPresented: Bool {
        showFDAOnboardingSheet
            || cleanupViewModel.isConfirmationPresented
            || uninstallerViewModel.isConfirmationPresented
            || uninstallerViewModel.runningPrompt != nil
            || trashBinsViewModel.isConfirmationPresented
            || loginItemsViewModel.isConfirmationPresented
            || backgroundItemsViewModel.isConfirmationPresented
    }

    public var canTriggerScanOrRefresh: Bool {
        guard !isAnyModalPresented else { return false }
        switch selectedSection {
        case .cleanup:
            return cleanupViewModel.phase != .scanning && cleanupViewModel.phase != .cleaning
        case .uninstaller:
            return uninstallerViewModel.phase != .loading && uninstallerViewModel.phase != .uninstalling
        case .trashBins:
            return !trashBinsViewModel.isBusy
        case .loginItems:
            return !loginItemsViewModel.isBusy
        case .backgroundItems:
            return !backgroundItemsViewModel.isBusy
        }
    }

    public var canTriggerPrimaryDestructiveAction: Bool {
        guard !isAnyModalPresented else { return false }
        switch selectedSection {
        case .cleanup:
            return cleanupViewModel.phase == .results && !cleanupViewModel.selectedItems.isEmpty
        case .uninstaller:
            return uninstallerViewModel.phase == .ready && !uninstallerViewModel.selectedApps.isEmpty
        case .trashBins:
            return !trashBinsViewModel.isBusy && !trashBinsViewModel.selectedItems.isEmpty
        case .loginItems:
            return !loginItemsViewModel.isBusy && !loginItemsViewModel.selectedItems.isEmpty
        case .backgroundItems:
            return !backgroundItemsViewModel.isBusy && !backgroundItemsViewModel.selectedItems.isEmpty
        }
    }

    /// Menu title of the ⌘⌫ command for the current section.
    public var primaryDestructiveActionTitle: String {
        switch selectedSection {
        case .cleanup: return String(localized: "Clean Selected")
        case .trashBins: return String(localized: "Empty Selected")
        case .uninstaller: return String(localized: "Uninstall Selected")
        case .loginItems, .backgroundItems: return String(localized: "Remove Selected")
        }
    }

    public init(
        settings: AppSettingsStore? = nil,
        helperClient: HelperClient = HelperClient()
    ) {
        let resolvedSettings = settings ?? AppSettingsStore()
        self.settings = resolvedSettings
        self.helperClient = helperClient
        self.backgroundItemsViewModel = BackgroundItemsViewModel(helperClient: helperClient)
        self.isDryRun = DryRunConfig.isEnabled()
        self.diskCapacity = DiskSpaceService.startupVolumeCapacity()
        self.hasFullDiskAccess = PermissionsService.hasFullDiskAccess()
        self.helperStatus = helperClient.currentStatus()
        self.launchAtLoginEnabled = PermissionsService.isLaunchAtLoginEnabled()

        if let stats = resolvedSettings.loadLastScanStats() {
            self.lastScanDate = stats.date
            self.lastScanJunkBytes = stats.bytes
        }
        if !self.hasFullDiskAccess && !resolvedSettings.didShowFDAOnboarding {
            self.showFDAOnboardingSheet = true
        }
    }

    public func refreshSystemState() {
        diskCapacity = DiskSpaceService.startupVolumeCapacity()
        hasFullDiskAccess = PermissionsService.hasFullDiskAccess()
        helperStatus = helperClient.currentStatus()
        launchAtLoginEnabled = PermissionsService.isLaunchAtLoginEnabled()
    }

    public func applyDockIconPolicy() {
        let policy: NSApplication.ActivationPolicy = settings.showDockIcon ? .regular : .accessory
        if NSApp?.activationPolicy() != policy {
            NSApp?.setActivationPolicy(policy)
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        helperErrorMessage = nil
        do {
            try PermissionsService.setLaunchAtLogin(enabled)
            launchAtLoginEnabled = PermissionsService.isLaunchAtLoginEnabled()
        } catch {
            launchAtLoginEnabled = PermissionsService.isLaunchAtLoginEnabled()
            helperErrorMessage = error.localizedDescription
        }
    }

    public func performHelperAction() async {
        helperErrorMessage = nil
        switch helperStatus {
        case .notInstalled:
            do {
                helperStatus = try await helperClient.registerIfNeeded()
            } catch {
                helperErrorMessage = error.localizedDescription
                helperStatus = helperClient.currentStatus()
            }
        case .requiresApproval:
            helperClient.openApprovalSettings()
        case .installed:
            do {
                helperStatus = try await helperClient.unregister()
            } catch {
                helperErrorMessage = error.localizedDescription
                helperStatus = helperClient.currentStatus()
            }
        case .unavailableNoSigningIdentity:
            break
        }
    }

    public func openMainWindow(
        using openWindow: OpenWindowAction,
        section: SidebarSection? = nil
    ) {
        if let section {
            selectedSection = section
        }
        openWindow(id: "main")
        NSApp?.activate(ignoringOtherApps: true)
    }

    public func triggerScanOrRefresh() {
        guard canTriggerScanOrRefresh else { return }
        switch selectedSection {
        case .cleanup:
            cleanupViewModel.startScan(appState: self)
        case .uninstaller:
            pendingUninstallerRefresh = true
        case .trashBins:
            trashBinsViewModel.scan(appState: self)
        case .loginItems:
            loginItemsViewModel.refresh()
        case .backgroundItems:
            backgroundItemsViewModel.refresh()
        }
    }

    public func triggerPrimaryDestructiveAction() {
        guard canTriggerPrimaryDestructiveAction else { return }
        switch selectedSection {
        case .cleanup:
            cleanupViewModel.requestCleanConfirmation()
        case .uninstaller:
            pendingCleanOrUninstallTrigger = true
        case .trashBins:
            trashBinsViewModel.requestEmptyConfirmation()
        case .loginItems:
            loginItemsViewModel.requestRemoveConfirmation()
        case .backgroundItems:
            backgroundItemsViewModel.requestRemoveConfirmation()
        }
    }

    public func handleDroppedFileURLs(_ urls: [URL], openWindow: OpenWindowAction? = nil) {
        let appURLs = urls.filter { url in
            url.isFileURL && url.pathExtension.lowercased() == "app"
        }
        guard !appURLs.isEmpty else { return }
        pendingDroppedAppURLs.append(contentsOf: appURLs)
        selectedSection = .uninstaller
        if let openWindow {
            openWindow(id: "main")
        }
        NSApp?.activate(ignoringOtherApps: true)
    }
}
