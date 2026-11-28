import AppKit
import MacCleanerCore
import SwiftUI

struct AppUpdaterView: View {
    @Bindable var appState: AppState

    private var viewModel: AppUpdaterViewModel { appState.appUpdaterViewModel }
    private var isOnlineAllowed: Bool { appState.settings.checkAppUpdatesOnline }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(String(localized: "App Updater"))
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        viewModel.check()
                    } label: {
                        Label(String(localized: "Check for Updates"), systemImage: "arrow.clockwise")
                    }
                    .disabled(viewModel.isBusy || !isOnlineAllowed)
                    .help(String(localized: "Check for Updates (Command R)"))
                }
            }
            .alert(
                String(localized: "App Updater"),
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

    @ViewBuilder
    private var content: some View {
        if !isOnlineAllowed {
            ContentUnavailableView {
                Label(String(localized: "Online Checks Are Off"), systemImage: "network.slash")
            } description: {
                Text(String(localized: "To find updates, Mac Cleaner asks each app's own update feed (Sparkle), Apple's App Store lookup service, and Homebrew for the latest version. Only app identifiers and feed addresses are sent. Nothing else in Mac Cleaner uses the network."))
            } actions: {
                Button(String(localized: "Turn On and Check")) {
                    appState.settings.checkAppUpdatesOnline = true
                    viewModel.check()
                }
                .buttonStyle(.glassProminent)
            }
        } else {
            switch viewModel.phase {
            case .idle:
                ContentUnavailableView {
                    Label(String(localized: "App Updater"), systemImage: "arrow.down.app")
                } description: {
                    Text(String(localized: "Finds newer versions of your apps from their developers, the App Store, and Homebrew."))
                } actions: {
                    Button(String(localized: "Check Now")) { viewModel.check() }
                        .buttonStyle(.glassProminent)
                }
            case .checking(let done, let total):
                VStack(spacing: 12) {
                    if total > 0 {
                        ProgressView(value: Double(done), total: Double(total))
                            .frame(maxWidth: 260)
                        Text(String(localized: "Checked \(done) of \(total) apps…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                        Text(String(localized: "Listing apps…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            case .ready:
                if let report = viewModel.report {
                    results(report)
                }
            }
        }
    }

    private func results(_ report: UpdateCheckReport) -> some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: report.updates.isEmpty ? "checkmark.seal.fill" : "arrow.down.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(report.updates.isEmpty ? .green : .accentColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(report.updates.isEmpty
                             ? String(localized: "All checked apps are up to date")
                             : String(localized: "\(report.updates.count) update(s) available"))
                            .font(.headline)
                        Text(String(localized: "\(report.upToDateCount) up to date · \(report.uncheckedCount) without an update source · checked \(report.checkedAt.formatted(date: .omitted, time: .shortened))"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            if !report.updates.isEmpty {
                Section(String(localized: "Updates")) {
                    ForEach(report.updates) { update in
                        updateRow(update)
                    }
                }
            }

            if !report.failures.isEmpty {
                Section {
                    ForEach(report.failures) { failure in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(failure.appName) · \(failure.source)").font(.callout.weight(.medium))
                            Text(failure.reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                } header: {
                    Text(String(localized: "Could not check"))
                }
            }
        }
        .listStyle(.inset)
    }

    private func updateRow(_ update: AppUpdate) -> some View {
        HStack(spacing: 10) {
            FileIconView(path: update.appPath, fallbackSystemImage: "app", size: 32)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(update.appName).font(.headline)
                    StatusBadge(text: update.source.title)
                }
                Text(String(localized: "\(update.installedVersion) → \(update.latestVersion)"))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let date = update.releaseDate {
                    Text(String(localized: "Released \(date.formatted(date: .abbreviated, time: .omitted))"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if let notes = update.releaseNotesURL {
                Button(String(localized: "Release Notes")) { NSWorkspace.shared.open(notes) }
                    .buttonStyle(.link)
            }
            Button(actionTitle(update)) { viewModel.update(update) }
                .buttonStyle(.glass)
                .help(actionHelp(update))
        }
        .padding(.vertical, 4)
        .contextMenu {
            if let download = update.downloadURL {
                Button(String(localized: "Download in Browser")) { NSWorkspace.shared.open(download) }
            }
            Button(String(localized: "Show in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: update.appPath)])
            }
        }
    }

    private func actionTitle(_ update: AppUpdate) -> String {
        switch update.source {
        case .appStore: return String(localized: "Open App Store")
        case .sparkle: return String(localized: "Open App")
        case .homebrew: return String(localized: "Copy Command")
        }
    }

    private func actionHelp(_ update: AppUpdate) -> String {
        switch update.source {
        case .appStore: return String(localized: "Opens the app's page in the App Store")
        case .sparkle: return String(localized: "Opens the app; use its Check for Updates menu to install the verified update")
        case .homebrew: return update.homebrewCommand ?? ""
        }
    }
}
