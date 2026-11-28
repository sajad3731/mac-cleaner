import AppKit
import MacCleanerCore
import SwiftUI

struct PrivacyView: View {
    @Bindable var appState: AppState

    private var viewModel: PrivacyViewModel { appState.privacyViewModel }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                if !viewModel.allItems.isEmpty && viewModel.phase != .cleaning {
                    SelectionActionBar(
                        summary: String(localized: "\(viewModel.selectedItems.count) item(s) selected"),
                        placeholder: String(localized: "Select the traces to remove"),
                        actionTitle: String(localized: "Remove"),
                        isActionDisabled: viewModel.selectedItems.isEmpty || viewModel.isBusy,
                        hasSelection: !viewModel.selectedItems.isEmpty,
                        action: { viewModel.requestCleanConfirmation() }
                    )
                    .padding()
                }
            }
            .navigationTitle(String(localized: "Privacy"))
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        viewModel.scan()
                    } label: {
                        Label(String(localized: "Refresh"), systemImage: "arrow.clockwise")
                    }
                    .disabled(viewModel.isBusy)
                    .help(String(localized: "Refresh (Command R)"))
                }
            }
            .confirmationDialog(
                String(localized: "Remove \(viewModel.selectedItems.count) privacy item(s)?"),
                isPresented: Bindable(viewModel).isConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button(String(localized: "Remove"), role: .destructive) {
                    viewModel.cleanSelected(isDryRun: appState.isDryRun)
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(confirmationMessage)
            }
            .alert(
                String(localized: "Privacy"),
                isPresented: Binding(
                    get: { viewModel.alertMessage != nil },
                    set: { if !$0 { viewModel.alertMessage = nil } }
                )
            ) {
                Button(String(localized: "OK"), role: .cancel) { viewModel.alertMessage = nil }
            } message: {
                Text(viewModel.alertMessage ?? "")
            }
            .onAppear { viewModel.scanIfNeeded() }
    }

    private var confirmationMessage: String {
        var text = String(localized: "The files are deleted permanently. Bookmarks and saved passwords are not touched.")
        if viewModel.selectedItems.contains(where: { $0.kind == .cookies }) {
            text += " " + String(localized: "Removing cookies signs you out of websites.")
        }
        if viewModel.selectedItems.contains(where: { $0.sourceID == "safari" && $0.kind == .browsingHistory }) {
            text += " " + String(localized: "If Safari syncs with iCloud, history from your other devices can come back.")
        }
        return text
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.phase == .cleaning {
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(appState.isDryRun ? String(localized: "Simulating…") : String(localized: "Removing privacy items…"))
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        } else if (viewModel.phase == .scanning || viewModel.phase == .idle) && viewModel.sources.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "Looking for browser and system traces…"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else if viewModel.sources.isEmpty {
            ContentUnavailableView(
                String(localized: "No Privacy Items"),
                systemImage: "hand.raised",
                description: Text(String(localized: "No browser history, cookies, or recent items were found."))
            )
        } else {
            List {
                if viewModel.hasProtectedItems {
                    Section {
                        HStack {
                            Label(String(localized: "Some items are protected by macOS. Grant Full Disk Access to remove them."), systemImage: "lock")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(String(localized: "Open Settings")) {
                                NSWorkspace.shared.open(PermissionsService.fullDiskAccessSettingsURL)
                            }
                        }
                    }
                }
                ForEach(viewModel.sources) { source in
                    Section {
                        ForEach(source.items) { item in
                            itemRow(item, source: source)
                        }
                    } header: {
                        sourceHeader(source)
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private func sourceHeader(_ source: PrivacySource) -> some View {
        HStack(spacing: 8) {
            FileIconView(path: appPath(for: source), fallbackSystemImage: "apple.logo", size: 18)
            Text(source.name)
            if source.isRunning {
                StatusBadge(text: String(localized: "Running — quit to clean"), tint: .orange)
                Button(String(localized: "Quit \(source.name)")) {
                    viewModel.quit(source)
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
    }

    private func appPath(for source: PrivacySource) -> String? {
        guard let bundleID = source.bundleIdentifier else { return "/System/Library/CoreServices/Finder.app" }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path
    }

    private func itemRow(_ item: PrivacyItem, source: PrivacySource) -> some View {
        let selectable = viewModel.isSelectable(item, in: source)
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { viewModel.selectedItemIDs.contains(item.id) && selectable },
                set: { viewModel.setSelected(item, $0) }
            )) { EmptyView() }
                .toggleStyle(.checkbox)
                .disabled(!selectable)
                .accessibilityLabel(String(localized: "Select \(source.name) \(item.kind.title)"))

            Image(systemName: symbol(for: item.kind))
                .frame(width: 20)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.kind.title).font(.body.weight(.medium))
                    if item.needsFullDiskAccess {
                        StatusBadge(text: String(localized: "Needs Full Disk Access"), tint: .orange)
                    }
                }
                Text(item.kind.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            if !item.paths.isEmpty {
                Text(item.sizeBytes.formatted(.byteCount(style: .file)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .opacity(selectable ? 1 : 0.6)
        .contextMenu {
            if let first = item.paths.first {
                Button(String(localized: "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting(item.paths.map { URL(filePath: $0) })
                }
                .disabled(first.isEmpty)
            }
        }
    }

    private func symbol(for kind: PrivacyItem.Kind) -> String {
        switch kind {
        case .browsingHistory: return "clock.arrow.circlepath"
        case .cookies: return "circle.grid.cross"
        case .formHistory: return "character.cursor.ibeam"
        case .recentItems: return "doc.on.clipboard"
        case .downloadHistory: return "arrow.down.doc"
        }
    }
}
