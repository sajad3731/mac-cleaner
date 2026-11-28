import AppKit
import MacCleanerCore
import SwiftUI

struct TrashBinsView: View {
    @Bindable var appState: AppState

    private var viewModel: TrashBinsViewModel { appState.trashBinsViewModel }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                if !viewModel.allItems.isEmpty && viewModel.phase != .emptying {
                    SelectionActionBar(
                        summary: String(localized: "\(viewModel.selectedItems.count) item(s) — \(viewModel.selectedBytes.formatted(.byteCount(style: .file)))"),
                        placeholder: String(localized: "Select items to delete"),
                        actionTitle: String(localized: "Empty"),
                        isActionDisabled: viewModel.selectedItems.isEmpty || viewModel.isBusy,
                        hasSelection: !viewModel.selectedItems.isEmpty,
                        action: { viewModel.requestEmptyConfirmation() }
                    )
                    .padding()
                }
            }
            .navigationTitle(String(localized: "Trash Bins"))
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        viewModel.scan(appState: appState)
                    } label: {
                        Label(String(localized: "Refresh"), systemImage: "arrow.clockwise")
                    }
                    .disabled(viewModel.isBusy)
                    .help(String(localized: "Refresh (Command R)"))
                }
            }
            .confirmationDialog(
                String(localized: "Permanently delete \(viewModel.selectedItems.count) item(s)?"),
                isPresented: Bindable(viewModel).isConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button(String(localized: "Delete \(viewModel.selectedBytes.formatted(.byteCount(style: .file)))"), role: .destructive) {
                    viewModel.emptySelected(appState: appState)
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(appState.isDryRun
                     ? String(localized: "Dry run: nothing is deleted; the log lists what would be.")
                     : String(localized: "This cannot be undone. Items deleted from a Trash cannot be put back."))
            }
            .alert(
                String(localized: "Trash Bins"),
                isPresented: Binding(
                    get: { viewModel.alertMessage != nil },
                    set: { if !$0 { viewModel.alertMessage = nil } }
                )
            ) {
                Button(String(localized: "OK"), role: .cancel) { viewModel.alertMessage = nil }
            } message: {
                Text(viewModel.alertMessage ?? "")
            }
            .onAppear { viewModel.scanIfNeeded(appState: appState) }
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.phase == .emptying {
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(appState.isDryRun ? String(localized: "Simulating…") : String(localized: "Deleting items…"))
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        } else if (viewModel.phase == .scanning || viewModel.phase == .idle) && viewModel.bins.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "Measuring Trash bins…"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else if viewModel.allItems.isEmpty && !viewModel.hasUnreadableBin {
            ContentUnavailableView(
                String(localized: "All Trash Bins Are Empty"),
                systemImage: "trash",
                description: Text(String(localized: "Nothing to delete in your Trash or on mounted drives."))
            )
        } else {
            List {
                Section {
                    HStack {
                        Text(String(localized: "Total in all bins"))
                        Spacer()
                        Text(viewModel.totalBytes.formatted(.byteCount(style: .file)))
                            .font(.headline.monospacedDigit())
                    }
                }
                ForEach(viewModel.bins) { bin in
                    Section {
                        binHeader(bin)
                        if !bin.isReadable {
                            unreadableNotice
                        } else if viewModel.expandedBinIDs.contains(bin.id) {
                            ForEach(bin.items) { item in
                                itemRow(item)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private func binHeader(_ bin: TrashBin) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                // Partly selected shows unchecked, so a click selects the whole bin.
                get: { viewModel.selectionState(of: bin) ?? false },
                set: { viewModel.setBinSelected(bin, $0) }
            )) { EmptyView() }
                .toggleStyle(.checkbox)
                .disabled(bin.items.isEmpty)
                .accessibilityLabel(String(localized: "Select all of \(bin.name)"))

            Image(systemName: bin.kind == .home ? "trash" : "externaldrive")
                .font(.title3)
                .frame(width: 26)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(bin.name).font(.headline)
                Text(bin.isReadable
                     ? String(localized: "\(bin.items.count) item(s)")
                     : String(localized: "Needs Full Disk Access"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(bin.totalBytes.formatted(.byteCount(style: .file)))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)

            if !bin.items.isEmpty {
                Button {
                    viewModel.toggleExpanded(bin)
                } label: {
                    Image(systemName: viewModel.expandedBinIDs.contains(bin.id) ? "chevron.down" : "chevron.right")
                        .frame(width: 16)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(viewModel.expandedBinIDs.contains(bin.id)
                                    ? String(localized: "Hide items")
                                    : String(localized: "Show items"))
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .contextMenu {
            Button(String(localized: "Show in Finder")) {
                NSWorkspace.shared.open(URL(filePath: bin.path, directoryHint: .isDirectory))
            }
        }
    }

    private func itemRow(_ item: CleanupItem) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { viewModel.selectedItemIDs.contains(item.id) },
                set: { viewModel.setItemSelected(item, $0) }
            )) { EmptyView() }
                .toggleStyle(.checkbox)
                .accessibilityLabel(String(localized: "Select \(item.displayName)"))

            FileIconView(path: item.path, fallbackSystemImage: "doc", size: 20)

            Text(item.displayName)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if let date = item.modifiedDate {
                Text(date.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(item.sizeBytes.formatted(.byteCount(style: .file)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 64, alignment: .trailing)
        }
        .padding(.leading, 36)
        .contextMenu {
            Button(String(localized: "Show in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: item.path)])
            }
        }
    }

    private var unreadableNotice: some View {
        HStack {
            Label(
                String(localized: "macOS protects this Trash. Grant Full Disk Access to see and delete its items."),
                systemImage: "lock"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            Spacer()
            Button(String(localized: "Open Settings")) {
                NSWorkspace.shared.open(PermissionsService.fullDiskAccessSettingsURL)
            }
        }
        .padding(.leading, 36)
    }
}
