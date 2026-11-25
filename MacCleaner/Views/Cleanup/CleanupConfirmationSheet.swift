import MacCleanerCore
import SwiftUI

struct CleanupConfirmationSheet: View {
    let viewModel: CleanupViewModel
    let isDryRun: Bool
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: isDryRun ? "eye" : "exclamationmark.triangle")
                    .font(.title2)
                    .foregroundStyle(isDryRun ? AnyShapeStyle(.tint) : AnyShapeStyle(.orange))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(isDryRun ? String(localized: "Confirm Dry-Run Clean") : String(localized: "Confirm Cleanup"))
                        .font(.title3.weight(.semibold))
                    Text(
                        String(
                            localized: "Total selected: \(viewModel.selectedBytes.formatted(.byteCount(style: .file)))"
                        )
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }

            if isDryRun {
                Label(
                    String(localized: "Dry-run mode is active. Actions will be logged without deleting files."),
                    systemImage: "info.circle"
                )
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10))
            }

            VStack(alignment: .leading, spacing: 10) {
                if !viewModel.selectedPermanentItems.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "xmark.bin")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                String(
                                    localized: "Permanently Deleted (\(viewModel.selectedPermanentItems.count) items — \(viewModel.selectedPermanentBytes.formatted(.byteCount(style: .file))))"
                                )
                            )
                            .font(.subheadline.weight(.medium))
                            Text(String(localized: "Caches, logs, temporary files, and installers are deleted permanently and cannot be recovered from Trash. Caches regenerate automatically as apps run."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if !viewModel.selectedTrashItems.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "trash")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                String(
                                    localized: "Trash Emptied (\(viewModel.selectedTrashItems.count) items — \(viewModel.selectedTrashBytes.formatted(.byteCount(style: .file))))"
                                )
                            )
                            .font(.subheadline.weight(.medium))
                            Text(String(localized: "Items in your Trash will be permanently erased."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))

            HStack {
                Button(String(localized: "Cancel")) {
                    dismiss()
                }
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(isDryRun ? String(localized: "Run Simulation") : String(localized: "Clean Permanently")) {
                    onConfirm()
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}
