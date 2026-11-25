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
                    onDone: {
                        viewModel.phase = .ready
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
            prompt: String(localized: "Search applications")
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
                onHelperAction: {
                    Task { await appState.performHelperAction() }
                },
                onConfirm: { viewModel.executeUninstall(appState: appState) }
            )
        }
        .alert(
            item: Binding(
                get: { viewModel.runningPrompt },
                set: { newValue in
                    if newValue == nil, let pending = viewModel.runningPrompt {
                        pending.resolve(.skip)
                    }
                    viewModel.runningPrompt = newValue
                }
            )
        ) { prompt in
            if prompt.isForcePhase {
                return Alert(
                    title: Text(String(localized: "\(prompt.app.name) is still running")),
                    message: Text(String(localized: "The application did not close gracefully. Do you want to force quit it to continue uninstalling?")),
                    primaryButton: .destructive(Text(String(localized: "Force Quit"))) {
                        prompt.resolve(.forceQuit)
                    },
                    secondaryButton: .cancel(Text(String(localized: "Skip App"))) {
                        prompt.resolve(.skip)
                    }
                )
            } else {
                return Alert(
                    title: Text(String(localized: "\(prompt.app.name) is currently running")),
                    message: Text(String(localized: "Quit \(prompt.app.name) before moving it to the Trash?")),
                    primaryButton: .default(Text(String(localized: "Quit"))) {
                        prompt.resolve(.quit)
                    },
                    secondaryButton: .cancel(Text(String(localized: "Skip App"))) {
                        prompt.resolve(.skip)
                    }
                )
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
                isSearchPresented = true
            }
        }
        .onChange(of: appState.pendingDroppedAppURLs) { _, _ in
            consumePendingAppStateEvents()
        }
    }

    private var mainContentView: some View {
        VStack(spacing: 0) {
            HSplitView {
                appListPane
                    .frame(minWidth: 280, idealWidth: 330)

                LeftoverTreeView(
                    selectedApps: viewModel.selectedApps,
                    leftoversByAppID: viewModel.leftoversByAppID,
                    helperStatus: appState.helperStatus,
                    reduceMotion: reduceMotion,
                    onToggleLeftover: { appID, leftoverID, isSelected in
                        viewModel.toggleLeftover(appID: appID, leftoverID: leftoverID, isSelected: isSelected)
                    }
                )
                .frame(minWidth: 320)
            }

            bottomGlassBar
                .padding()
        }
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
            } else if viewModel.filteredAndSortedApps.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "shippingbox")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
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
                List(viewModel.filteredAndSortedApps) { app in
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
                .listStyle(.inset)
            }
        }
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
    }
}
