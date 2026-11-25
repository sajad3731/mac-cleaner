import AppKit
import MacCleanerCore
import SwiftUI

struct CleanupResultView: View {
    let report: CleanupReport
    let reduceMotion: Bool
    let onDone: () -> Void
    let onScanAgain: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: report.isDryRun ? "eye.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(.tint)

            VStack(spacing: 6) {
                Text(report.isDryRun ? String(localized: "Dry Run Complete") : String(localized: "Cleanup Complete"))
                    .font(.title2.weight(.semibold))

                Text(
                    report.isDryRun
                        ? String(localized: "Would free \(report.freedBytes.formatted(.byteCount(style: .file)))")
                        : String(localized: "Freed \(report.freedBytes.formatted(.byteCount(style: .file)))")
                )
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)
                .contentTransition(reduceMotion ? .identity : .numericText())

                Text(
                    String(
                        localized: "\(report.cleanedCount) items cleaned, \(report.emptiedTrashCount) Trash items emptied, \(report.skippedItems.count) skipped"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            if !report.skippedItems.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "Skipped Items"))
                        .font(.subheadline.weight(.semibold))

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(report.skippedItems) { skipped in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(skipped.path)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(skipped.reason)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Divider()
                            }
                        }
                    }
                    .frame(maxHeight: 160)
                }
                .padding(12)
                .frame(maxWidth: 520)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
            }

            HStack(spacing: 10) {
                Button(String(localized: "Open Log")) {
                    NSWorkspace.shared.open(report.logFileURL)
                }
                .buttonStyle(.glass)

                Button(String(localized: "Reveal Log in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([report.logFileURL])
                }
                .buttonStyle(.glass)
            }

            Spacer()

            GlassEffectContainer {
                HStack {
                    Button(String(localized: "Done")) {
                        onDone()
                    }
                    .buttonStyle(.glass)

                    Spacer()

                    Button(String(localized: "Scan Again")) {
                        onScanAgain()
                    }
                    .buttonStyle(.glassProminent)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: Capsule())
            }
        }
        .padding()
    }
}
