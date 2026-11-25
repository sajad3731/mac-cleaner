import AppKit
import Foundation
import MacCleanerCore
import Observation
import SwiftUI

public enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case cleanup
    case uninstaller

    public var id: String { rawValue }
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

    public var hasFullDiskAccess: Bool
    public var showFDAOnboardingSheet = false
    public var helperStatus: HelperStatus
    public var launchAtLoginEnabled: Bool
    public var helperErrorMessage: String?

    public var pendingCleanupScan = false
    public var pendingCleanupConfirmation = false
    public var pendingUninstallerRefresh = false
    public var pendingCleanOrUninstallTrigger = false
    public var searchFocusRequestID = UUID()
    public var pendingDroppedAppURLs: [URL] = []

    public init(
        settings: AppSettingsStore? = nil,
        helperClient: HelperClient = HelperClient()
    ) {
        let resolvedSettings = settings ?? AppSettingsStore()
        self.settings = resolvedSettings
        self.helperClient = helperClient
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
        switch selectedSection {
        case .cleanup:
            if cleanupViewModel.phase != .scanning && cleanupViewModel.phase != .cleaning {
                cleanupViewModel.startScan(appState: self)
            }
        case .uninstaller:
            if uninstallerViewModel.phase != .loading && uninstallerViewModel.phase != .uninstalling {
                pendingUninstallerRefresh = true
            }
        }
    }

    public func triggerPrimaryDestructiveAction() {
        switch selectedSection {
        case .cleanup:
            if cleanupViewModel.phase == .results && !cleanupViewModel.selectedItems.isEmpty {
                cleanupViewModel.requestCleanConfirmation()
            }
        case .uninstaller:
            if uninstallerViewModel.phase == .ready && !uninstallerViewModel.selectedApps.isEmpty {
                pendingCleanOrUninstallTrigger = true
            }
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
