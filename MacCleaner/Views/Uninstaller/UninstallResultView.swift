import AppKit
import MacCleanerCore
import SwiftUI

struct UninstallResultView: View {
    let report: UninstallReport
    let reduceMotion: Bool
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Spacer()

            Image(systemName: report.isDryRun ? "eye.circle.fill" : "trash.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(.tint)

            VStack(spacing: 6) {
                Text(report.isDryRun ? String(localized: "Dry Run Complete") : String(localized: "Moved to Trash"))
                    .font(.title2.weight(.semibold))

                Text(
                    report.isDryRun
                        ? String(localized: "Would move \(report.totalBytesMoved.formatted(.byteCount(style: .file))) to Trash")
                        : String(localized: "Moved \(report.totalBytesMoved.formatted(.byteCount(style: .file))) to Trash")
                )
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)
                .contentTransition(reduceMotion ? .identity : .numericText())

                Text(
                    String(
                        localized: "\(report.succeededItems.count) items processed, \(report.failedItems.count) skipped or failed"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !report.succeededItems.isEmpty {
                        Text(String(localized: "Processed Items"))
                            .font(.subheadline.weight(.semibold))
                        ForEach(report.succeededItems) { item in
                            HStack {
                                Image(systemName: "checkmark.circle")
                                    .foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.displayName)
                                        .font(.caption.weight(.medium))
                                    Text(item.path)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                if item.bytesAffected > 0 {
                                    Text(item.bytesAffected.formatted(.byteCount(style: .file)))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    if !report.failedItems.isEmpty {
                        Divider()
                            .padding(.vertical, 4)
                        Text(String(localized: "Failed or Skipped"))
                            .font(.subheadline.weight(.semibold))
                        ForEach(report.failedItems) { item in
                            HStack(alignment: .top) {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.displayName)
                                        .font(.caption.weight(.medium))
                                    Text(item.path)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if case .failed(let reason) = item.status {
                                        Text(reason)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: 560, maxHeight: 240)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))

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
                    Spacer()
                    Button(String(localized: "Done")) {
                        onDone()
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
