import MacCleanerCore
import SwiftUI

struct CleanupView: View {
    @Bindable var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var viewModel: CleanupViewModel { appState.cleanupViewModel }

    var body: some View {
        Group {
            switch viewModel.phase {
            case .empty:
                emptyStateView
            case .scanning:
                scanningView
            case .results:
                resultsView
            case .cleaning:
                cleaningView
            case .completed(let report):
                CleanupResultView(
                    report: report,
                    reduceMotion: reduceMotion,
                    onDone: { viewModel.resetToEmpty() },
                    onScanAgain: { viewModel.startScan(appState: appState) }
                )
            }
        }
        .navigationTitle(String(localized: "Cleanup"))
        .sheet(
            isPresented: Binding(
                get: { viewModel.isConfirmationPresented },
                set: { viewModel.isConfirmationPresented = $0 }
            )
        ) {
            CleanupConfirmationSheet(
                viewModel: viewModel,
                isDryRun: appState.isDryRun,
                onConfirm: { viewModel.executeClean(appState: appState) }
            )
        }
        .onChange(of: appState.pendingCleanupScan) { _, pending in
            if pending {
                appState.pendingCleanupScan = false
                viewModel.startScan(appState: appState)
            }
        }
        .onChange(of: appState.pendingCleanupConfirmation) { _, pending in
            guard pending else { return }
            if viewModel.phase == .results {
                appState.pendingCleanupConfirmation = false
                viewModel.requestCleanConfirmation()
            } else if viewModel.phase == .empty {
                viewModel.startScan(appState: appState)
            }
        }
        .onAppear {
            if appState.pendingCleanupScan {
                appState.pendingCleanupScan = false
                viewModel.startScan(appState: appState)
            } else if appState.pendingCleanupConfirmation {
                if viewModel.phase == .results {
                    appState.pendingCleanupConfirmation = false
                    viewModel.requestCleanConfirmation()
                } else if viewModel.phase == .empty {
                    viewModel.startScan(appState: appState)
                }
            }
        }
    }

    // MARK: - Empty

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Spacer()

            Button {
                viewModel.startScan(appState: appState)
            } label: {
                Label(String(localized: "Scan"), systemImage: "magnifyingglass")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 28)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .accessibilityLabel(String(localized: "Scan for caches, logs, and junk files"))

            if let capacity = appState.diskCapacity {
                Text(
                    String(
                        localized: "Available on startup disk: \(capacity.availableBytes.formatted(.byteCount(style: .file)))"
                    )
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .accessibilityLabel(String(localized: "Available space on startup disk: \(capacity.availableBytes.formatted(.byteCount(style: .file)))"))
            }

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Spacer()
        }
        .padding()
    }

    // MARK: - Scanning

    private var scanningView: some View {
        VStack(spacing: 0) {
            List(CleanupCategoryID.allCases) { categoryID in
                let progress = viewModel.progressByCategory[categoryID] ?? .scanning
                HStack(spacing: 12) {
                    if reduceMotion {
                        Image(systemName: categoryID.symbolName)
                            .font(.title3)
                            .foregroundStyle(.tint)
                            .frame(width: 24)
                    } else {
                        Image(systemName: categoryID.symbolName)
                            .font(.title3)
                            .foregroundStyle(.tint)
                            .symbolEffect(.pulse, isActive: progress == .scanning)
                            .frame(width: 24)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(categoryID.title)
                            .font(.headline)
                        Text(categoryID.explanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    switch progress {
                    case .scanning:
                        ProgressView()
                            .controlSize(.small)
                    case .finished(let bytes, let locked):
                        if locked {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.secondary)
                        } else {
                            Text(bytes.formatted(.byteCount(style: .file)))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .contentTransition(reduceMotion ? .identity : .numericText())
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .listStyle(.inset)

            GlassEffectContainer {
                HStack {
                    Text(String(localized: "Scanning…"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Button(String(localized: "Cancel")) {
                        viewModel.cancelScan()
                    }
                    .buttonStyle(.glass)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: Capsule())
            }
            .padding()
        }
    }

    // MARK: - Results

    private var resultsView: some View {
        VStack(spacing: 0) {
            if viewModel.totalFoundBytes == 0 && viewModel.categories.allSatisfy({ !$0.accessState.isLocked }) {
                Label(
                    String(localized: "No junk files found. Your system is clean."),
                    systemImage: "checkmark.circle"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 10)
            }

            List {
                ForEach(viewModel.categories) { category in
                    CleanupCategoryRow(
                        category: category,
                        isExpanded: viewModel.expandedCategoryIDs.contains(category.id),
                        reduceMotion: reduceMotion,
                        onToggleExpand: {
                            viewModel.toggleExpansion(for: category.id)
                        },
                        onToggleCategory: { isSelected in
                            viewModel.toggleCategory(category.id, isSelected: isSelected)
                        },
                        onToggleItem: { itemID, isSelected in
                            viewModel.toggleItem(categoryID: category.id, itemID: itemID, isSelected: isSelected)
                        },
                        onUnlockHelper: {
                            Task {
                                await appState.performHelperAction()
                                if appState.helperStatus == .installed {
                                    viewModel.startScan(appState: appState)
                                }
                            }
                        }
                    )
                }
            }
            .listStyle(.inset)

            GlassEffectContainer {
                HStack(spacing: 12) {
                    Text(String(localized: "\(viewModel.selectedBytes.formatted(.byteCount(style: .file))) selected"))
                        .font(.callout.weight(.semibold))
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .accessibilityLabel(String(localized: "\(viewModel.selectedBytes.formatted(.byteCount(style: .file))) selected for cleanup"))

                    Spacer()

                    Button(String(localized: "Re-scan")) {
                        viewModel.startScan(appState: appState)
                    }
                    .buttonStyle(.glass)
                    .accessibilityHint(String(localized: "Scans all categories again (Command R)"))

                    Button(String(localized: "Clean")) {
                        viewModel.requestCleanConfirmation()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(viewModel.selectedItems.isEmpty)
                    .accessibilityLabel(String(localized: "Clean selected items"))
                    .accessibilityValue(viewModel.selectedBytes.formatted(.byteCount(style: .file)))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: Capsule())
            }
            .padding()
        }
    }

    // MARK: - Cleaning

    private var cleaningView: some View {
        VStack(spacing: 14) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text(appState.isDryRun ? String(localized: "Simulating cleanup…") : String(localized: "Cleaning selected items…"))
                .font(.headline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding()
    }
}
