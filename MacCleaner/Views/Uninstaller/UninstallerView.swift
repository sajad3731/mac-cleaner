import AppKit
import MacCleanerCore
import SwiftUI

struct UninstallerView: View {
    @Bindable var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSearchPresented = false

    private var viewModel: UninstallerViewModel { appState.uninstallerViewModel }

    var body: some View {
        Group {
            switch viewModel.phase {
            case .completed(let report):
                UninstallResultView(
                    report: report,
                    reduceMotion: reduceMotion,
                    hasFullDiskAccess: appState.hasFullDiskAccess,
                    onRetry: {
                        viewModel.retryFailedItems(of: report, appState: appState)
                    },
                    onOpenFullDiskAccess: {
                        NSWorkspace.shared.open(PermissionsService.fullDiskAccessSettingsURL)
                    },
                    onDone: {
                        viewModel.finishResults()
                    }
                )
            case .uninstalling:
                VStack(spacing: 14) {
                    Spacer()
                    ProgressView()
                        .controlSize(.large)
                    Text(
                        appState.isDryRun
                            ? String(localized: "Simulating uninstall…")
                            : String(localized: "Moving selected apps and leftovers to Trash…")
                    )
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding()
            default:
                mainContentView
            }
        }
        .navigationTitle(String(localized: "Uninstaller"))
        .searchable(
            text: Bindable(viewModel).searchText,
            isPresented: $isSearchPresented,
            prompt: String(localized: "Search apps")
        )
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker(String(localized: "Sort"), selection: Bindable(viewModel).sortOrder) {
                    Text(String(localized: "Name")).tag(AppSortOrder.name)
                    Text(String(localized: "Size")).tag(AppSortOrder.size)
                    Text(String(localized: "Last Used")).tag(AppSortOrder.lastUsed)
                }
                .pickerStyle(.menu)
                .accessibilityLabel(String(localized: "Sort applications"))

                Button {
                    viewModel.refreshInventory()
                } label: {
                    Label(String(localized: "Refresh"), systemImage: "arrow.clockwise")
                }
                .disabled(viewModel.phase == .loading || viewModel.phase == .uninstalling)
                .accessibilityHint(String(localized: "Refreshes installed applications list (Command R)"))
            }
        }
        .sheet(
            isPresented: Binding(
                get: { viewModel.isConfirmationPresented },
                set: { viewModel.isConfirmationPresented = $0 }
            )
        ) {
            UninstallConfirmationSheet(
                viewModel: viewModel,
                helperStatus: appState.helperStatus,
                isDryRun: appState.isDryRun,
                hasFullDiskAccess: appState.hasFullDiskAccess,
                onHelperAction: {
                    Task { await appState.performHelperAction() }
                },
                onOpenFullDiskAccess: {
                    NSWorkspace.shared.open(PermissionsService.fullDiskAccessSettingsURL)
                },
                onConfirm: { viewModel.executeUninstall(appState: appState) }
            )
            .onAppear { appState.refreshSystemState() }
        }
        .alert(
            runningAlertTitle,
            isPresented: Binding(
                get: { viewModel.runningPrompt != nil },
                set: { newValue in
                    if !newValue, let pending = viewModel.runningPrompt {
                        pending.resolve(.skip)
                        viewModel.runningPrompt = nil
                    }
                }
            ),
            presenting: viewModel.runningPrompt
        ) { prompt in
            if prompt.isForcePhase {
                Button(String(localized: "Force Quit"), role: .destructive) {
                    viewModel.runningPrompt = nil
                    prompt.resolve(.forceQuit)
                }
                Button(String(localized: "Skip App"), role: .cancel) {
                    viewModel.runningPrompt = nil
                    prompt.resolve(.skip)
                }
            } else {
                Button(String(localized: "Quit")) {
                    viewModel.runningPrompt = nil
                    prompt.resolve(.quit)
                }
                .keyboardShortcut(.defaultAction)
                Button(String(localized: "Skip App"), role: .cancel) {
                    viewModel.runningPrompt = nil
                    prompt.resolve(.skip)
                }
            }
        } message: { prompt in
            if prompt.isForcePhase {
                Text(String(localized: "The application did not close gracefully. Do you want to force quit it to continue uninstalling?"))
            } else {
                Text(String(localized: "Quit \(prompt.app.name) before moving it to the Trash?"))
            }
        }
        .alert(
            String(localized: "Uninstaller"),
            isPresented: Binding(
                get: { viewModel.infoAlertMessage != nil },
                set: { if !$0 { viewModel.infoAlertMessage = nil } }
            )
        ) {
            Button(String(localized: "OK"), role: .cancel) {
                viewModel.infoAlertMessage = nil
            }
        } message: {
            Text(viewModel.infoAlertMessage ?? "")
        }
        .onAppear {
            viewModel.loadInventoryIfNeeded()
            consumePendingAppStateEvents()
        }
        .onChange(of: appState.pendingUninstallerRefresh) { _, pending in
            if pending {
                appState.pendingUninstallerRefresh = false
                viewModel.refreshInventory()
            }
        }
        .onChange(of: appState.pendingCleanOrUninstallTrigger) { _, pending in
            if pending && appState.selectedSection == .uninstaller {
                appState.pendingCleanOrUninstallTrigger = false
                viewModel.requestUninstallConfirmation()
            }
        }
        .onChange(of: appState.searchFocusRequestID) { _, _ in
            if appState.selectedSection == .uninstaller {
                appState.pendingSearchFocus = false
                isSearchPresented = true
            }
        }
        .onChange(of: appState.pendingDroppedAppURLs) { _, _ in
            consumePendingAppStateEvents()
        }
    }

    private var runningAlertTitle: String {
        guard let prompt = viewModel.runningPrompt else { return "" }
        return prompt.isForcePhase
            ? String(localized: "\(prompt.app.name) is still running")
            : String(localized: "\(prompt.app.name) is currently running")
    }

    private var mainContentView: some View {
        VStack(spacing: 0) {
            HSplitView {
                appListPane
                    .frame(minWidth: 300, idealWidth: 340, maxWidth: 420)

                LeftoverTreeView(
                    selectedApps: viewModel.selectedApps,
                    leftoversByAppID: viewModel.leftoversByAppID,
                    helperStatus: appState.helperStatus,
                    reduceMotion: reduceMotion,
                    onToggleLeftover: { appID, leftoverID, isSelected in
                        viewModel.toggleLeftover(appID: appID, leftoverID: leftoverID, isSelected: isSelected)
                    },
                    onToggleApp: { app, isSelected in
                        viewModel.toggleAppSelection(app, isSelected: isSelected)
                    }
                )
                .frame(minWidth: 280, idealWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            bottomGlassBar
                .frame(minWidth: 0, maxWidth: .infinity)
                .padding()
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
    }

    private var appListPane: some View {
        Group {
            if viewModel.phase == .loading && viewModel.apps.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    ProgressView()
                    Text(String(localized: "Scanning installed applications…"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.filteredAndSortedApps.isEmpty && viewModel.filteredAndSortedRemovedApps.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "shippingbox")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(
                        viewModel.searchText.isEmpty
                            ? String(localized: "No third-party applications found.")
                            : String(localized: "No applications match \"\(viewModel.searchText)\".")
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section {
                        ForEach(viewModel.filteredAndSortedApps) { app in
                            appRow(app)
                        }
                    } header: {
                        if !viewModel.removedApps.isEmpty {
                            Text(String(localized: "Installed"))
                        }
                    }

                    if !viewModel.filteredAndSortedRemovedApps.isEmpty {
                        Section {
                            ForEach(viewModel.filteredAndSortedRemovedApps) { app in
                                appRow(app)
                            }
                        } header: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "Removed Apps"))
                                Text(String(localized: "Already deleted; their leftovers are still on this Mac."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textCase(nil)
                            }
                        }
                    } else if viewModel.isFindingRemovedApps && viewModel.searchText.isEmpty {
                        Section {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(String(localized: "Looking for leftovers of deleted apps…"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func appRow(_ app: InstalledApp) -> some View {
        AppRowView(
            app: app,
            totalBytes: viewModel.totalSizeForDisplay(app: app),
            isSelected: viewModel.selectedAppIDs.contains(app.id),
            reduceMotion: reduceMotion,
            onToggle: { isSelected in
                viewModel.toggleAppSelection(app, isSelected: isSelected)
            }
        )
    }

    private var bottomGlassBar: some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                if viewModel.selectedApps.isEmpty {
                    Text(String(localized: "Select apps or drop an .app bundle"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text(
                        String(
                            localized: "\(viewModel.selectedApps.count) app(s) — \(viewModel.totalSelectedBytes.formatted(.byteCount(style: .file)))"
                        )
                    )
                    .font(.callout.weight(.semibold))
                    .contentTransition(reduceMotion ? .identity : .numericText())
                }

                Spacer()

                Button(String(localized: "Uninstall")) {
                    viewModel.requestUninstallConfirmation()
                }
                .buttonStyle(.glassProminent)
                .disabled(viewModel.selectedApps.isEmpty)
                .accessibilityLabel(String(localized: "Uninstall selected applications"))
                .accessibilityValue(viewModel.totalSelectedBytes.formatted(.byteCount(style: .file)))
                .accessibilityHint(String(localized: "Opens uninstall confirmation (Command Delete)"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: Capsule())
        }
    }

    private func consumePendingAppStateEvents() {
        if !appState.pendingDroppedAppURLs.isEmpty {
            let urls = appState.pendingDroppedAppURLs
            appState.pendingDroppedAppURLs.removeAll()
            viewModel.handleDroppedAppURLs(urls)
        }
        if appState.pendingUninstallerRefresh {
            appState.pendingUninstallerRefresh = false
            viewModel.refreshInventory()
        }
        if appState.pendingSearchFocus {
            appState.pendingSearchFocus = false
            isSearchPresented = true
        }
    }
}
