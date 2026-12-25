import AppKit
import Foundation
import MacCleanerCore
import Observation
import SwiftUI

/// Sidebar headings, in display order.
public enum SidebarGroup: String, CaseIterable, Identifiable, Sendable {
    case cleanup
    case applications
    case protection
    case speed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cleanup: return String(localized: "Cleanup")
        case .applications: return String(localized: "Applications")
        case .protection: return String(localized: "Protection")
        case .speed: return String(localized: "Speed")
        }
    }

    public var sections: [SidebarSection] {
        SidebarSection.allCases.filter { $0.group == self }
    }
}

public enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case cleanup
    case trashBins
    case maintenance
    case uninstaller
    case appUpdater
    case loginItems
    case backgroundItems
    case appPermissions
    case malware
    case privacy
    case performance

    public var id: String { rawValue }

    public var group: SidebarGroup {
        switch self {
        case .cleanup, .trashBins, .maintenance: return .cleanup
        case .uninstaller, .appUpdater, .loginItems, .backgroundItems, .appPermissions: return .applications
        case .malware, .privacy: return .protection
        case .performance: return .speed
        }
    }

    public var title: String {
        switch self {
        case .cleanup: return String(localized: "Cleanup")
        case .trashBins: return String(localized: "Trash Bins")
        case .maintenance: return String(localized: "Maintenance")
        case .performance: return String(localized: "Performance")
        case .uninstaller: return String(localized: "Uninstaller")
        case .appUpdater: return String(localized: "App Updater")
        case .loginItems: return String(localized: "Login Items")
        case .backgroundItems: return String(localized: "Background Items")
        case .appPermissions: return String(localized: "App Permissions")
        case .malware: return String(localized: "Malware Finder")
        case .privacy: return String(localized: "Privacy")
        }
    }

    public var systemImage: String {
        switch self {
        case .cleanup: return "sparkles"
        case .trashBins: return "trash"
        case .maintenance: return "wrench.and.screwdriver"
        case .performance: return "gauge.with.dots.needle.67percent"
        case .uninstaller: return "shippingbox"
        case .appUpdater: return "arrow.down.app"
        case .loginItems: return "person.badge.key"
        case .backgroundItems: return "gearshape.2"
        case .appPermissions: return "lock.shield"
        case .malware: return "ladybug"
        case .privacy: return "hand.raised"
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
    public let maintenanceViewModel = MaintenanceViewModel()
    public let performanceViewModel = PerformanceViewModel()
    public let loginItemsViewModel = LoginItemsViewModel()
    public let appUpdaterViewModel = AppUpdaterViewModel()
    public let appPermissionsViewModel = AppPermissionsViewModel()
    public let privacyViewModel = PrivacyViewModel()
    public let backgroundItemsViewModel: BackgroundItemsViewModel
    public let malwareViewModel: MalwareViewModel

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
            || appPermissionsViewModel.isConfirmationPresented
            || privacyViewModel.isConfirmationPresented
            || malwareViewModel.isConfirmationPresented
            || maintenanceViewModel.isConfirmationPresented
            || performanceViewModel.quitRequest != nil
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
        case .appUpdater:
            return !appUpdaterViewModel.isBusy && settings.checkAppUpdatesOnline
        case .loginItems:
            return !loginItemsViewModel.isBusy
        case .backgroundItems:
            return !backgroundItemsViewModel.isBusy
        case .appPermissions:
            return !appPermissionsViewModel.isBusy
        case .privacy:
            return !privacyViewModel.isBusy
        case .malware:
            return !malwareViewModel.isBusy
        case .maintenance:
            return false
        case .performance:
            return true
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
        case .appUpdater:
            return false
        case .loginItems:
            return !loginItemsViewModel.isBusy && !loginItemsViewModel.selectedItems.isEmpty
        case .backgroundItems:
            return !backgroundItemsViewModel.isBusy && !backgroundItemsViewModel.selectedItems.isEmpty
        case .appPermissions:
            return !appPermissionsViewModel.isBusy && !appPermissionsViewModel.selectedGrants.isEmpty
        case .privacy:
            return !privacyViewModel.isBusy && !privacyViewModel.selectedItems.isEmpty
        case .malware:
            return !malwareViewModel.isBusy && !malwareViewModel.selectedFindings.isEmpty
        case .maintenance:
            return !maintenanceViewModel.isBusy && !maintenanceViewModel.selectedIDs.isEmpty
        case .performance:
            return false
        }
    }

    /// Menu title of the ⌘⌫ command for the current section.
    public var primaryDestructiveActionTitle: String {
        switch selectedSection {
        case .cleanup: return String(localized: "Clean Selected")
        case .trashBins: return String(localized: "Empty Selected")
        case .uninstaller: return String(localized: "Uninstall Selected")
        case .appUpdater: return String(localized: "Remove Selected")
        case .loginItems, .backgroundItems, .privacy, .malware: return String(localized: "Remove Selected")
        case .appPermissions: return String(localized: "Reset Selected")
        case .maintenance: return String(localized: "Run Selected")
        case .performance: return String(localized: "Clean Selected")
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
        self.malwareViewModel = MalwareViewModel(helperClient: helperClient)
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

    /// Keeps the menu bar's "last scan" figure in step with what a cleanup removed.
    public func subtractCleanedBytes(_ bytes: Int64) {
        guard let date = lastScanDate, let junk = lastScanJunkBytes else { return }
        let remaining = max(0, junk - bytes)
        lastScanJunkBytes = remaining
        settings.saveLastScanStats(date: date, bytes: remaining)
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
        case .appUpdater:
            appUpdaterViewModel.check()
        case .loginItems:
            loginItemsViewModel.refresh()
        case .backgroundItems:
            backgroundItemsViewModel.refresh()
        case .appPermissions:
            appPermissionsViewModel.refresh()
        case .privacy:
            privacyViewModel.scan()
        case .malware:
            malwareViewModel.scan()
        case .maintenance:
            break
        case .performance:
            Task { await performanceViewModel.sampleOnce() }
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
        case .appUpdater:
            break
        case .loginItems:
            loginItemsViewModel.requestRemoveConfirmation()
        case .backgroundItems:
            backgroundItemsViewModel.requestRemoveConfirmation()
        case .appPermissions:
            appPermissionsViewModel.requestResetConfirmation()
        case .privacy:
            privacyViewModel.requestCleanConfirmation()
        case .malware:
            malwareViewModel.requestRemoveConfirmation()
        case .maintenance:
            maintenanceViewModel.requestRunConfirmation()
        case .performance:
            break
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
