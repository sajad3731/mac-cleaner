import MacCleanerCore
import SwiftUI

struct MaintenanceView: View {
    @Bindable var appState: AppState

    private var viewModel: MaintenanceViewModel { appState.maintenanceViewModel }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(String(localized: "Maintenance"))
            .confirmationDialog(
                String(localized: "Run \(viewModel.selectedTasks.count) maintenance task(s)?"),
                isPresented: Bindable(viewModel).isConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button(String(localized: "Run")) {
                    viewModel.runSelected(isDryRun: appState.isDryRun)
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(confirmationMessage)
            }
            .alert(
                String(localized: "Maintenance"),
                isPresented: Binding(
                    get: { viewModel.alertMessage != nil },
                    set: { if !$0 { viewModel.alertMessage = nil } }
                )
            ) {
                Button(String(localized: "OK"), role: .cancel) { viewModel.alertMessage = nil }
            } message: {
                Text(viewModel.alertMessage ?? "")
            }
    }

    private var confirmationMessage: String {
        var lines: [String] = []
        if viewModel.selectedTasks.contains(where: \.needsAdmin) {
            lines.append(String(localized: "Some tasks need an administrator password; macOS asks once for all of them."))
        }
        if viewModel.selectedIDs.contains(.reindexSpotlight) {
            lines.append(String(localized: "Spotlight search is incomplete until reindexing finishes."))
        }
        if viewModel.selectedIDs.contains(.resetFontCache) {
            lines.append(String(localized: "Restart or log out after resetting font caches."))
        }
        return lines.isEmpty ? String(localized: "The tasks run one after another.") : lines.joined(separator: "\n\n")
    }

    @ViewBuilder
    private var content: some View {
        if case .finished(let results) = viewModel.phase {
            resultsList(results)
        } else {
            taskList
                .safeAreaInset(edge: .bottom) {
                    SelectionActionBar(
                        summary: String(localized: "\(viewModel.selectedTasks.count) task(s) selected"),
                        placeholder: String(localized: "Select tasks to run"),
                        actionTitle: viewModel.isBusy ? String(localized: "Running…") : String(localized: "Run"),
                        isActionDisabled: viewModel.selectedIDs.isEmpty || viewModel.isBusy,
                        hasSelection: !viewModel.selectedIDs.isEmpty,
                        action: { viewModel.requestRunConfirmation() }
                    )
                    .padding()
                }
        }
    }

    private var taskList: some View {
        List {
            Section {
                ForEach(MaintenanceTask.all) { task in
                    taskRow(task)
                }
            } footer: {
                Text(String(localized: "Recommended tasks are checked. None of them deletes your documents."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.inset)
        .disabled(viewModel.isBusy)
    }

    private func taskRow(_ task: MaintenanceTask) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle(isOn: Binding(
                get: { viewModel.selectedIDs.contains(task.taskID) },
                set: { viewModel.setSelected(task.taskID, $0) }
            )) { EmptyView() }
                .toggleStyle(.checkbox)
                .accessibilityLabel(String(localized: "Select \(task.title)"))

            Image(systemName: task.systemImage)
                .font(.title3)
                .frame(width: 26)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(task.title).font(.headline)
                    if task.needsAdmin {
                        Image(systemName: "lock")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help(String(localized: "Needs an administrator password"))
                    }
                }
                Text(task.explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(lastRunText(task.taskID))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            if viewModel.isRunning(task.taskID) {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !viewModel.isBusy else { return }
            viewModel.setSelected(task.taskID, !viewModel.selectedIDs.contains(task.taskID))
        }
    }

    private func lastRunText(_ id: MaintenanceTaskID) -> String {
        guard let date = viewModel.lastRunDates[id] else { return String(localized: "Never run") }
        return String(localized: "Last run \(date.formatted(.relative(presentation: .named)))")
    }

    private func resultsList(_ results: [MaintenanceResult]) -> some View {
        List {
            Section {
                ForEach(results) { result in
                    let task = MaintenanceTask.task(result.taskID)
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: result.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(result.succeeded ? .green : .red)
                            .font(.title3)
                            .accessibilityLabel(result.succeeded ? String(localized: "Succeeded") : String(localized: "Failed"))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(task.title).font(.headline)
                            if !result.output.isEmpty {
                                Text(result.output)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .lineLimit(8)
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
            } header: {
                Text(results.first?.isDryRun == true ? String(localized: "Dry run: nothing was run") : String(localized: "Results"))
            }
        }
        .listStyle(.inset)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button(String(localized: "Done")) { viewModel.finishResults() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
    }
}
