import AppKit
import MacCleanerCore
import SwiftUI

struct SettingsView: View {
    @Bindable var appState: AppState
    @State private var selectedExclusionIDs: Set<UUID> = []
    @State private var isAddingBundleID = false
    @State private var newBundleID = ""
    @FocusState private var isBundleIDFieldFocused: Bool

    var body: some View {
        Form {
            Section(String(localized: "General")) {
                Toggle(
                    String(localized: "Launch at login"),
                    isOn: Binding(
                        get: { appState.launchAtLoginEnabled },
                        set: { appState.setLaunchAtLogin($0) }
                    )
                )

                Toggle(
                    String(localized: "Show Dock icon"),
                    isOn: Binding(
                        get: { appState.settings.showDockIcon },
                        set: { newValue in
                            appState.settings.showDockIcon = newValue
                            appState.applyDockIconPolicy()
                        }
                    )
                )
            }

            Section {
                Toggle(
                    String(localized: "Check for app updates online"),
                    isOn: Binding(
                        get: { appState.settings.checkAppUpdatesOnline },
                        set: { appState.settings.checkAppUpdatesOnline = $0 }
                    )
                )
            } header: {
                Text(String(localized: "Network"))
            } footer: {
                Text(String(localized: "Only App Updater uses the network, and only when you check. It contacts each app's own update feed, Apple's App Store lookup, and Homebrew. Everything else in Mac Cleaner works offline."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(String(localized: "Cleanup Rules")) {
                Toggle(
                    String(localized: "Skip caches of running apps"),
                    isOn: Binding(
                        get: { appState.settings.skipRunningAppCaches },
                        set: { appState.settings.skipRunningAppCaches = $0 }
                    )
                )

                Stepper(
                    value: Binding(
                        get: { appState.settings.logAgeThresholdDays },
                        set: { appState.settings.logAgeThresholdDays = $0 }
                    ),
                    in: 1...365
                ) {
                    Text(String(localized: "Log age threshold: \(appState.settings.logAgeThresholdDays) days"))
                }

                Stepper(
                    value: Binding(
                        get: { appState.settings.oldInstallerAgeThresholdDays },
                        set: { appState.settings.oldInstallerAgeThresholdDays = $0 }
                    ),
                    in: 1...365
                ) {
                    Text(String(localized: "Old installer age threshold: \(appState.settings.oldInstallerAgeThresholdDays) days"))
                }
            }

            Section(String(localized: "Exclusions")) {
                if appState.settings.exclusions.isEmpty {
                    Text(String(localized: "No excluded paths or bundle IDs."))
                        .foregroundStyle(.secondary)
                        .font(.callout)
                } else {
                    List(appState.settings.exclusions, selection: $selectedExclusionIDs) { entry in
                        HStack {
                            Image(systemName: entry.kind == .path ? "folder" : "app")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(entry.value)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(entry.value)
                            Spacer()
                            Text(entry.kind == .path ? String(localized: "Path") : String(localized: "Bundle ID"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                    }
                    .frame(height: 110)
                    .accessibilityLabel(String(localized: "Exclusions list"))
                    .onDeleteCommand {
                        removeSelectedExclusions()
                    }
                }

                HStack {
                    Button(String(localized: "Add Path…")) {
                        pickExclusionPath()
                    }

                    Button(String(localized: "Add Bundle ID…")) {
                        isAddingBundleID.toggle()
                        if isAddingBundleID {
                            isBundleIDFieldFocused = true
                        } else {
                            newBundleID = ""
                            isBundleIDFieldFocused = false
                        }
                    }

                    Spacer()

                    Button(String(localized: "Remove"), role: .destructive) {
                        removeSelectedExclusions()
                    }
                    .disabled(selectedExclusionIDs.isEmpty)
                    .accessibilityHint(String(localized: "Removes the selected exclusions from the list"))
                }

                if isAddingBundleID {
                    HStack {
                        TextField(String(localized: "com.example.App"), text: $newBundleID)
                            .textFieldStyle(.roundedBorder)
                            .focused($isBundleIDFieldFocused)
                            .onSubmit {
                                commitBundleID()
                            }
                            .onExitCommand {
                                cancelBundleIDEntry()
                            }

                        Button(String(localized: "Add")) {
                            commitBundleID()
                        }
                        .disabled(newBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button(String(localized: "Cancel"), role: .cancel) {
                            cancelBundleIDEntry()
                        }
                    }
                }
            }

            Section(String(localized: "System Cleanup Helper")) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(helperStatusTitle)
                            .font(.body.weight(.medium))
                        Text(helperStatusSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    helperActionButton
                }

                if let error = appState.helperErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            appState.refreshSystemState()
        }
    }

    private var helperStatusTitle: String {
        switch appState.helperStatus {
        case .installed:
            return String(localized: "Installed")
        case .requiresApproval:
            return String(localized: "Needs approval")
        case .notInstalled:
            return String(localized: "Not installed")
        case .unavailableNoSigningIdentity:
            return String(localized: "Unavailable")
        }
    }

    private var helperStatusSubtitle: String {
        switch appState.helperStatus {
        case .installed:
            return String(localized: "Privileged helper is active for system caches and logs.")
        case .requiresApproval:
            return String(localized: "Approve Mac Cleaner in System Settings → Login Items.")
        case .notInstalled:
            return String(localized: "Installed only when you enable system cleanup or remove root files.")
        case .unavailableNoSigningIdentity:
            return String(localized: "Requires an Apple Developer signing identity; user-level features still work.")
        }
    }

    @ViewBuilder
    private var helperActionButton: some View {
        switch appState.helperStatus {
        case .installed:
            Button(String(localized: "Uninstall")) {
                Task { await appState.performHelperAction() }
            }
        case .requiresApproval:
            Button(String(localized: "Open System Settings")) {
                Task { await appState.performHelperAction() }
            }
        case .notInstalled:
            Button(String(localized: "Install")) {
                Task { await appState.performHelperAction() }
            }
        case .unavailableNoSigningIdentity:
            Button(String(localized: "Locked")) {}
                .disabled(true)
        }
    }

    private func pickExclusionPath() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            for url in panel.urls {
                appState.settings.addExclusion(kind: .path, rawValue: url.path)
            }
        }
    }

    private func commitBundleID() {
        appState.settings.addExclusion(kind: .bundleID, rawValue: newBundleID)
        newBundleID = ""
        isAddingBundleID = false
        isBundleIDFieldFocused = false
    }

    private func cancelBundleIDEntry() {
        newBundleID = ""
        isAddingBundleID = false
        isBundleIDFieldFocused = false
    }

    private func removeSelectedExclusions() {
        guard !selectedExclusionIDs.isEmpty else { return }
        appState.settings.removeExclusions(ids: selectedExclusionIDs)
        selectedExclusionIDs.removeAll()
    }
}
