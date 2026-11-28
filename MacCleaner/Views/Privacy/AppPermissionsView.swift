import AppKit
import MacCleanerCore
import SwiftUI

struct AppPermissionsView: View {
    @Bindable var appState: AppState

    private var viewModel: AppPermissionsViewModel { appState.appPermissionsViewModel }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                if viewModel.phase == .ready && !viewModel.grants.isEmpty {
                    SelectionActionBar(
                        summary: String(localized: "\(viewModel.selectedGrants.count) permission(s) selected"),
                        placeholder: String(localized: "Select permissions to reset"),
                        actionTitle: String(localized: "Reset"),
                        isActionDisabled: viewModel.selectedGrants.isEmpty || viewModel.isBusy,
                        hasSelection: !viewModel.selectedGrants.isEmpty,
                        action: { viewModel.requestResetConfirmation() }
                    )
                    .padding()
                }
            }
            .navigationTitle(String(localized: "App Permissions"))
            .searchable(text: Bindable(viewModel).searchText, prompt: String(localized: "Search apps or permissions"))
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Picker(String(localized: "Show"), selection: Bindable(viewModel).filter) {
                        ForEach(AppPermissionsViewModel.Filter.allCases) { filter in
                            Text(filter.title).tag(filter)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel(String(localized: "Filter permissions"))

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
                String(localized: "Reset \(viewModel.selectedGrants.count) permission(s)?"),
                isPresented: Bindable(viewModel).isConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button(String(localized: "Reset"), role: .destructive) {
                    viewModel.resetSelected(isDryRun: appState.isDryRun)
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(confirmationMessage)
            }
            .alert(
                String(localized: "App Permissions"),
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
            .onChange(of: appState.hasFullDiskAccess) { _, granted in
                if granted && viewModel.phase == .needsFullDiskAccess { viewModel.refresh() }
            }
    }

    private var confirmationMessage: String {
        var text = String(localized: "The app loses this access and asks again the next time it needs it. Resetting a permission resets it for every folder or app it covers.")
        if viewModel.selectedGrants.contains(where: { $0.database == .system }) {
            text += "\n\n" + String(localized: "Some permissions are stored by the system, so macOS asks for an administrator password.")
        }
        return text
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.phase {
        case .idle, .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "Reading app permissions…"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        case .resetting:
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(appState.isDryRun ? String(localized: "Simulating…") : String(localized: "Resetting permissions…"))
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        case .needsFullDiskAccess:
            ContentUnavailableView {
                Label(String(localized: "Full Disk Access Needed"), systemImage: "lock.shield")
            } description: {
                Text(String(localized: "macOS keeps the list of app permissions in a protected database. Grant Mac Cleaner Full Disk Access, then refresh."))
            } actions: {
                Button(String(localized: "Open Full Disk Access Settings")) {
                    NSWorkspace.shared.open(PermissionsService.fullDiskAccessSettingsURL)
                }
                Button(String(localized: "Try Again")) { viewModel.refresh() }
            }
        case .failed(let message):
            ContentUnavailableView {
                Label(String(localized: "Could Not Read Permissions"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(String(localized: "Try Again")) { viewModel.refresh() }
            }
        case .ready:
            if viewModel.groups.isEmpty {
                ContentUnavailableView(
                    viewModel.grants.isEmpty ? String(localized: "No App Permissions") : String(localized: "No Matching Permissions"),
                    systemImage: "lock.shield",
                    description: Text(viewModel.grants.isEmpty
                                      ? String(localized: "No third-party app has asked for protected access yet.")
                                      : String(localized: "Change the filter or search text."))
                )
            } else {
                List {
                    ForEach(viewModel.groups) { group in
                        Section {
                            ForEach(group.grants) { grant in
                                grantRow(grant)
                            }
                        } header: {
                            HStack(spacing: 8) {
                                Image(systemName: group.info.systemImage)
                                    .accessibilityHidden(true)
                                Text(group.info.title)
                                Text("\(group.grants.count)").foregroundStyle(.secondary)
                                Spacer()
                                Button(String(localized: "Open in Settings")) {
                                    NSWorkspace.shared.open(group.info.settingsURL)
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func grantRow(_ grant: PermissionGrant) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { viewModel.selectedIDs.contains(grant.id) && grant.canReset },
                set: { viewModel.setSelected(grant, $0) }
            )) { EmptyView() }
                .toggleStyle(.checkbox)
                .disabled(!grant.canReset)
                .help(grant.canReset ? "" : String(localized: "This entry is a command-line tool; change it in System Settings."))
                .accessibilityLabel(String(localized: "Select \(viewModel.displayName(for: grant))"))

            FileIconView(path: viewModel.appPath(for: grant), fallbackSystemImage: "terminal", size: 26)

            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.displayName(for: grant))
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(subtitle(for: grant))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            accessBadge(grant.access)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button(String(localized: "Open in Settings")) {
                NSWorkspace.shared.open(grant.info.settingsURL)
            }
            Button(String(localized: "Copy Identifier")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(grant.client, forType: .string)
            }
        }
    }

    private func subtitle(for grant: PermissionGrant) -> String {
        var parts = [grant.client]
        if let target = viewModel.targetName(for: grant) {
            parts.append(String(localized: "controls \(target)"))
        }
        if let date = grant.lastModified {
            parts.append(date.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func accessBadge(_ access: PermissionGrant.Access) -> some View {
        switch access {
        case .allowed:
            StatusBadge(text: String(localized: "Allowed"), tint: .green)
        case .limited:
            StatusBadge(text: String(localized: "Limited"), tint: .blue)
        case .denied:
            StatusBadge(text: String(localized: "Denied"), tint: .red)
        case .other(let value):
            StatusBadge(text: String(localized: "State \(value)"))
        }
    }
}
