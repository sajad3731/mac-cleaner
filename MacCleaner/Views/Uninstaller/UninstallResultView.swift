import AppKit
import MacCleanerCore
import SwiftUI

struct UninstallResultView: View {
    let report: UninstallReport
    let reduceMotion: Bool
    let hasFullDiskAccess: Bool
    let onRetry: () -> Void
    let onOpenFullDiskAccess: () -> Void
    let onDone: () -> Void

    private var canRetry: Bool {
        !report.isDryRun && !report.failedItems.isEmpty
    }

    private var needsFullDiskAccess: Bool {
        !hasFullDiskAccess && !report.failedForMissingFullDiskAccess.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 18) {
                Image(systemName: headerSymbol)
                    .font(.system(size: 48))
                    .foregroundStyle(report.failedItems.isEmpty || report.isDryRun ? Color.accentColor : Color.orange)
                    .accessibilityHidden(true)

                VStack(spacing: 6) {
                    Text(headerTitle)
                        .font(.title2.weight(.semibold))

                    Text(
                        report.isDryRun
                            ? String(localized: "Would move \(report.totalBytesMoved.formatted(.byteCount(style: .file))) to Trash")
                            : String(localized: "Moved \(report.totalBytesMoved.formatted(.byteCount(style: .file))) to Trash")
                    )
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.secondary)
                    .contentTransition(reduceMotion ? .identity : .numericText())

                    Text(summaryLine)
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    if !report.isDryRun && !report.appsStillInstalled.isEmpty {
                        Label(
                            String(
                                localized: "Still installed: \(report.appsStillInstalled.map(\.displayName).joined(separator: ", ")). See the reasons below."
                            ),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    }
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
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.displayName)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                        Text(abbreviatedPath(item.path))
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(item.path)
                                    }
                                    Spacer(minLength: 8)
                                    if let statusText = statusLabel(item.status) {
                                        Text(statusText)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    if item.bytesAffected > 0 {
                                        Text(item.bytesAffected.formatted(.byteCount(style: .file)))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                                .accessibilityElement(children: .combine)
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
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.displayName)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                        Text(abbreviatedPath(item.path))
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(item.path)
                                        if case .failed(let reason) = item.status {
                                            Text(reason)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    if FileManager.default.fileExists(atPath: item.path) {
                                        Button {
                                            NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: item.path)])
                                        } label: {
                                            Image(systemName: "magnifyingglass")
                                        }
                                        .buttonStyle(.borderless)
                                        .help(String(localized: "Show in Finder"))
                                        .accessibilityLabel(String(localized: "Show in Finder"))
                                    }
                                }
                                .accessibilityElement(children: .contain)
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(maxWidth: 560, maxHeight: 240)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))

                if needsFullDiskAccess {
                    HStack(spacing: 10) {
                        Label(
                            String(localized: "Some app data folders need Full Disk Access. Turn it on for Mac Cleaner, then retry."),
                            systemImage: "lock.shield"
                        )
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        Button(String(localized: "Open Full Disk Access Settings"), action: onOpenFullDiskAccess)
                            .buttonStyle(.glass)
                    }
                    .frame(maxWidth: 560)
                }

                HStack(spacing: 10) {
                    if canRetry {
                        Button(String(localized: "Retry Failed Items"), action: onRetry)
                            .buttonStyle(.glass)
                    }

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

            HStack {
                Spacer()
                Button(String(localized: "Done")) {
                    onDone()
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerSymbol: String {
        if report.isDryRun { return "eye.circle.fill" }
        if report.failedItems.isEmpty { return "trash.circle.fill" }
        return report.succeededItems.isEmpty ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"
    }

    private var headerTitle: String {
        if report.isDryRun { return String(localized: "Dry Run Complete") }
        if report.failedItems.isEmpty { return String(localized: "Moved to Trash") }
        if report.succeededItems.isEmpty { return String(localized: "Nothing Was Removed") }
        return String(localized: "Partially Uninstalled")
    }

    private var summaryLine: String {
        var parts: [String] = []
        let moved = report.movedItemCount
        parts.append(
            report.isDryRun
                ? String(localized: "\(moved) items would be moved to Trash")
                : String(localized: "\(moved) items moved to Trash")
        )
        if report.stoppedCount > 0 {
            parts.append(
                report.isDryRun
                    ? String(localized: "\(report.stoppedCount) background jobs would be stopped")
                    : String(localized: "\(report.stoppedCount) background jobs stopped")
            )
        }
        if report.forgottenReceiptCount > 0 {
            parts.append(String(localized: "\(report.forgottenReceiptCount) package receipts"))
        }
        parts.append(String(localized: "\(report.failedItems.count) failed"))
        return parts.joined(separator: " · ")
    }

    private func statusLabel(_ status: UninstallOutcomeItem.Status) -> String? {
        switch status {
        case .bootedOut: return String(localized: "Stopped")
        case .terminated: return String(localized: "Quit")
        case .forgotten: return String(localized: "Forgotten")
        case .trashed, .dryRun, .failed: return nil
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
