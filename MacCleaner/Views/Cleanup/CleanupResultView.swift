import AppKit
import MacCleanerCore
import SwiftUI

struct CleanupResultView: View {
    let report: CleanupReport
    let reduceMotion: Bool
    let onDone: () -> Void
    let onScanAgain: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 20) {
                Image(systemName: report.isDryRun ? "eye.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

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
                                        Text(abbreviatedPath(skipped.path))
                                            .font(.caption.monospaced())
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(skipped.path)
                                        Text(skipped.reason)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .accessibilityElement(children: .combine)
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
            }
            .padding()

            Spacer()

            GlassEffectContainer {
                HStack {
                    Button(String(localized: "Done")) {
                        onDone()
                    }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    Button(String(localized: "Scan Again")) {
                        onScanAgain()
                    }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: Capsule())
            }
            .padding()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
