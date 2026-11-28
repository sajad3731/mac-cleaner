import AppKit
import MacCleanerCore
import SwiftUI

struct LoginItemsView: View {
    @Bindable var appState: AppState

    private var viewModel: LoginItemsViewModel { appState.loginItemsViewModel }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                if viewModel.phase == .ready && !viewModel.items.isEmpty {
                    SelectionActionBar(
                        summary: String(localized: "\(viewModel.selectedItems.count) item(s) selected"),
                        placeholder: String(localized: "Select apps that should stop opening at login"),
                        actionTitle: String(localized: "Remove"),
                        isActionDisabled: viewModel.selectedItems.isEmpty || viewModel.isBusy,
                        hasSelection: !viewModel.selectedItems.isEmpty,
                        action: { viewModel.requestRemoveConfirmation() }
                    )
                    .padding()
                }
            }
            .navigationTitle(String(localized: "Login Items"))
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        NSWorkspace.shared.open(SystemSettingsLinks.loginItems)
                    } label: {
                        Label(String(localized: "Open Login Items Settings"), systemImage: "gear")
                    }
                    .help(String(localized: "Open System Settings → General → Login Items & Extensions"))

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
                String(localized: "Remove \(viewModel.selectedItems.count) login item(s)?"),
                isPresented: Bindable(viewModel).isConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button(String(localized: "Remove"), role: .destructive) {
                    viewModel.removeSelected(isDryRun: appState.isDryRun)
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "They stop opening when you log in. The apps themselves are not deleted."))
            }
            .alert(
                String(localized: "Login Items"),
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

    @ViewBuilder
    private var content: some View {
        switch viewModel.phase {
        case .idle, .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "Reading login items…"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        case .removing:
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(appState.isDryRun ? String(localized: "Simulating removal…") : String(localized: "Removing login items…"))
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        case .automationDenied:
            ContentUnavailableView {
                Label(String(localized: "Permission Needed"), systemImage: "hand.raised")
            } description: {
                Text(String(localized: "Mac Cleaner reads login items through System Events. Allow it in System Settings → Privacy & Security → Automation, then refresh."))
            } actions: {
                Button(String(localized: "Open Automation Settings")) {
                    NSWorkspace.shared.open(SystemSettingsLinks.automation)
                }
                Button(String(localized: "Try Again")) { viewModel.refresh() }
            }
        case .failed(let message):
            ContentUnavailableView {
                Label(String(localized: "Could Not Read Login Items"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(String(localized: "Try Again")) { viewModel.refresh() }
            }
        case .ready:
            if viewModel.items.isEmpty {
                ContentUnavailableView(
                    String(localized: "No Login Items"),
                    systemImage: "person.badge.key",
                    description: Text(String(localized: "Nothing opens automatically when you log in. Background helpers are under Background Items."))
                )
            } else {
                List {
                    Section {
                        ForEach(viewModel.items) { item in
                            LoginItemRow(
                                item: item,
                                isSelected: viewModel.selectedIDs.contains(item.id),
                                onSelect: { viewModel.toggleSelection(item, isSelected: $0) }
                            )
                        }
                    } footer: {
                        Text(String(localized: "Apps that run helpers in the background without opening a window are listed under Background Items."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .listStyle(.inset)
            }
        }
    }
}

private struct LoginItemRow: View {
    let item: LoginItem
    let isSelected: Bool
    let onSelect: (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { isSelected }, set: { onSelect($0) })) { EmptyView() }
                .toggleStyle(.checkbox)
                .accessibilityLabel(String(localized: "Select \(item.name)"))

            FileIconView(path: item.exists ? item.path : nil, fallbackSystemImage: "questionmark.app.dashed", size: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.headline)
                        .lineLimit(1)
                    if item.isHidden {
                        StatusBadge(text: String(localized: "Hidden"))
                    }
                    if !item.exists {
                        StatusBadge(text: String(localized: "Missing"), tint: .orange)
                    }
                }
                Text(item.path.isEmpty ? String(localized: "Unknown location") : item.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { onSelect(!isSelected) }
        .contextMenu {
            if item.exists {
                Button(String(localized: "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: item.path)])
                }
            }
        }
    }
}
