import AppKit
import MacCleanerCore
import SwiftUI

struct AppRowView: View {
    let app: InstalledApp
    let totalBytes: Int64
    let isSelected: Bool
    let reduceMotion: Bool
    let onToggle: (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Toggle(
                isOn: Binding(
                    get: { isSelected },
                    set: { onToggle($0) }
                )
            ) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel(String(localized: "Select \(app.name)"))
            .accessibilityValue(
                "v\(app.version), \(totalBytes.formatted(.byteCount(style: .file)))"
            )

            Image(nsImage: NSWorkspace.shared.icon(forFile: app.bundleURL.path))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if app.isAppStoreApp {
                        Text(String(localized: "App Store"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                }

                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Text(totalBytes.formatted(.byteCount(style: .file)))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .contentTransition(reduceMotion ? .identity : .numericText())
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            onToggle(!isSelected)
        }
    }

    private var subtitleText: String {
        if let lastUsed = app.lastUsedDate {
            return "v\(app.version) · \(lastUsed.formatted(.relative(presentation: .named)))"
        }
        return "v\(app.version)"
    }
}
