import MacCleanerCore
import SwiftUI

struct UninstallConfirmationSheet: View {
    let viewModel: UninstallerViewModel
    let helperStatus: HelperStatus
    let isDryRun: Bool
    let hasFullDiskAccess: Bool
    let onHelperAction: () -> Void
    let onOpenFullDiskAccess: () -> Void
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: isDryRun ? "eye" : "trash")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(isDryRun ? String(localized: "Confirm Dry-Run Uninstall") : String(localized: "Move Apps to Trash"))
                        .font(.title3.weight(.semibold))
                    Text(
                        String(
                            localized: "\(viewModel.selectedApps.count) app(s) — \(viewModel.totalSelectedBytes.formatted(.byteCount(style: .file))) total"
                        )
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }

            if isDryRun {
                Label(
                    String(localized: "Dry-run mode is active. Nothing will be quit or moved to the Trash."),
                    systemImage: "info.circle"
                )
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Running background services of these apps are stopped first. Applications and all checked items are then moved to the Trash and can be recovered until you empty it."))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)

                if viewModel.hasSelectedRootItems && helperStatus != .installed {
                    HStack(spacing: 8) {
                        Label(
                            String(localized: "Some items are owned by the system. macOS will ask for an administrator password once to stop their background services and move them to the Trash."),
                            systemImage: "lock.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if helperStatus == .notInstalled {
                            Button(String(localized: "Install Helper"), action: onHelperAction)
                                .buttonStyle(.glass)
                                .controlSize(.small)
                        } else if helperStatus == .requiresApproval {
                            Button(String(localized: "Approve…"), action: onHelperAction)
                                .buttonStyle(.glass)
                                .controlSize(.small)
                        }
                    }
                }

                if !hasFullDiskAccess && viewModel.selectedProtectedContainerCount > 0 {
                    HStack(spacing: 8) {
                        Label(
                            String(localized: "\(viewModel.selectedProtectedContainerCount) app data folders in ~/Library/Containers can only be moved with Full Disk Access. Without it, macOS keeps them."),
                            systemImage: "lock.shield"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(String(localized: "Open Settings"), action: onOpenFullDiskAccess)
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                }

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(viewModel.selectedApps) { app in
                            let checkedCount = (viewModel.leftoversByAppID[app.id] ?? []).count(where: \.isSelected)
                            HStack(spacing: 8) {
                                Text(app.name)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 8)
                                if viewModel.isFindingLeftovers(for: app.id) {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .accessibilityLabel(String(localized: "Finding leftovers"))
                                } else {
                                    Text(String(localized: "\(checkedCount) leftovers"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                Text(viewModel.totalSizeForDisplay(app: app).formatted(.byteCount(style: .file)))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                }
                .frame(maxHeight: 140)
            }
            .padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))

            HStack {
                Button(String(localized: "Cancel")) {
                    dismiss()
                }
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)

                Spacer()

                if viewModel.isFindingLeftovers {
                    Text(String(localized: "Finding leftovers…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button(isDryRun ? String(localized: "Run Simulation") : String(localized: "Move to Trash")) {
                    onConfirm()
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(viewModel.isFindingLeftovers)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}
