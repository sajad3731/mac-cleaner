import AppKit
import MacCleanerCore
import SwiftUI

struct BackgroundItemsView: View {
    @Bindable var appState: AppState

    private var viewModel: BackgroundItemsViewModel { appState.backgroundItemsViewModel }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                SelectionActionBar(
                    summary: String(localized: "\(viewModel.selectedItems.count) item(s) selected"),
                    placeholder: String(localized: "Select items to remove their launch files"),
                    actionTitle: String(localized: "Remove"),
                    isActionDisabled: viewModel.selectedItems.isEmpty || viewModel.isBusy,
                    hasSelection: !viewModel.selectedItems.isEmpty,
                    action: { viewModel.requestRemoveConfirmation() }
                )
                .padding()
            }
            .navigationTitle(String(localized: "Background Items"))
            .searchable(text: Bindable(viewModel).searchText, prompt: String(localized: "Search background items"))
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Picker(String(localized: "Show"), selection: Bindable(viewModel).filter) {
                        ForEach(BackgroundItemsViewModel.Filter.allCases) { filter in
                            Text(filter.title).tag(filter)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel(String(localized: "Filter background items"))

                    Button {
                        viewModel.refresh()
                    } label: {
                        Label(String(localized: "Refresh"), systemImage: "arrow.clockwise")
                    }
                    .disabled(viewModel.isBusy)
                    .help(String(localized: "Refresh (Command R)"))
                }
            }
            .confirmationDialog(
                String(localized: "Remove \(viewModel.selectedItems.count) background item(s)?"),
                isPresented: Bindable(viewModel).isConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button(String(localized: "Move to Trash"), role: .destructive) {
                    viewModel.removeSelected(isDryRun: appState.isDryRun)
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(confirmationMessage)
            }
            .alert(
                String(localized: "Background Items"),
                isPresented: Binding(
                    get: { viewModel.alertMessage != nil },
                    set: { if !$0 { viewModel.alertMessage = nil } }
                )
            ) {
                Button(String(localized: "OK"), role: .cancel) { viewModel.alertMessage = nil }
            } message: {
                Text(viewModel.alertMessage ?? "")
            }
            .onAppear { viewModel.loadIfNeeded() }
    }

    private var confirmationMessage: String {
        var text = String(localized: "Each job is stopped and its launch file moves to the Trash. The app that installed it may add it back the next time it runs; to keep it off, turn it off instead.")
        if viewModel.selectedItems.contains(where: { $0.needsAdminToRemove || $0.kind == .daemon }) {
            text += "\n\n" + String(localized: "Some items belong to the system, so macOS asks for an administrator password.")
        }
        return text
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.phase == .loading && viewModel.items.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "Reading launch agents and daemons…"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else if viewModel.phase == .removing {
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(appState.isDryRun ? String(localized: "Simulating removal…") : String(localized: "Removing background items…"))
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        } else if viewModel.groups.isEmpty {
            ContentUnavailableView(
                viewModel.items.isEmpty
                    ? String(localized: "No Background Items")
                    : String(localized: "No Matching Items"),
                systemImage: "gearshape.2",
                description: Text(
                    viewModel.items.isEmpty
                        ? String(localized: "No third-party launch agents or daemons are installed.")
                        : String(localized: "Change the filter or search text.")
                )
            )
        } else {
            List {
                if viewModel.brokenCount > 0 && viewModel.filter != .broken {
                    Section {
                        Label(
                            String(localized: "\(viewModel.brokenCount) item(s) start a program that no longer exists, usually left behind by a deleted app. They are safe to remove."),
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.callout)
                        .foregroundStyle(.orange)
                    }
                }
                ForEach(viewModel.groups) { group in
                    Section {
                        ForEach(group.items) { item in
                            BackgroundItemRow(
                                item: item,
                                isSelected: viewModel.selectedIDs.contains(item.id),
                                isToggling: viewModel.togglingIDs.contains(item.id),
                                isDisabled: viewModel.isBusy,
                                onSelect: { viewModel.toggleSelection(item, isSelected: $0) },
                                onSetEnabled: { viewModel.setEnabled(item, enabled: $0, isDryRun: appState.isDryRun) }
                            )
                        }
                    } header: {
                        HStack(spacing: 8) {
                            FileIconView(path: group.appPath, fallbackSystemImage: "gearshape", size: 18)
                            Text(group.name)
                            Text("\(group.items.count)")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }
}

private struct BackgroundItemRow: View {
    let item: BackgroundItem
    let isSelected: Bool
    let isToggling: Bool
    let isDisabled: Bool
    let onSelect: (Bool) -> Void
    let onSetEnabled: (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { isSelected }, set: { onSelect($0) })) { EmptyView() }
                .toggleStyle(.checkbox)
                .accessibilityLabel(String(localized: "Select \(item.label)"))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.label)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    StatusBadge(text: kindTitle)
                    if item.isRunning {
                        StatusBadge(text: String(localized: "Running"), tint: .green)
                    } else if item.isLoaded {
                        StatusBadge(text: String(localized: "Loaded"))
                            .help(String(localized: "Loaded by launchd; starts on demand"))
                    }
                    if item.isProgramMissing {
                        StatusBadge(text: String(localized: "Program missing"), tint: .orange)
                    }
                }
                Text(item.programPath ?? item.plistPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.programPath ?? item.plistPath)
            }

            Spacer(minLength: 8)

            if isToggling {
                ProgressView().controlSize(.small)
            } else if item.needsAdminToToggle {
                Image(systemName: "lock")
                    .foregroundStyle(.secondary)
                    .help(String(localized: "Turning a system daemon on or off asks for an administrator password."))
                    .accessibilityHidden(true)
            }

            Toggle(isOn: Binding(get: { item.isEnabled }, set: { onSetEnabled($0) })) { EmptyView() }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(isToggling || isDisabled)
                .accessibilityLabel(String(localized: "Enable \(item.label)"))
                .help(item.isEnabled ? String(localized: "Turn off: stops it now and keeps it off after restart") : String(localized: "Turn on"))
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu {
            Button(String(localized: "Show Launch File in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: item.plistPath)])
            }
            if let program = item.programPath, !item.isProgramMissing {
                Button(String(localized: "Show Program in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: program)])
                }
            }
            Button(String(localized: "Copy Label")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.label, forType: .string)
            }
        }
    }

    private var kindTitle: String {
        switch item.kind {
        case .userAgent: return String(localized: "Agent")
        case .systemAgent: return String(localized: "All-users agent")
        case .daemon: return String(localized: "System daemon")
        }
    }
}
