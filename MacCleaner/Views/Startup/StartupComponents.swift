import AppKit
import SwiftUI

/// Finder icon of a file or bundle, or a symbol when there is no path or the path is gone.
struct FileIconView: View {
    let path: String?
    let fallbackSystemImage: String
    let size: CGFloat

    var body: some View {
        Group {
            if let path, FileManager.default.fileExists(atPath: path) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                    .resizable()
                    .interpolation(.high)
            } else {
                Image(systemName: fallbackSystemImage)
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.18)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Small capsule label used for item states (Running, Hidden, Missing…).
struct StatusBadge: View {
    let text: String
    var tint: Color? = nil

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background((tint ?? .secondary).opacity(0.14), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

/// Bottom bar with a selection summary and one prominent action, matching the Uninstaller's.
struct SelectionActionBar: View {
    let summary: String
    let placeholder: String
    let actionTitle: String
    let isActionDisabled: Bool
    let hasSelection: Bool
    let action: () -> Void

    var body: some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                Text(hasSelection ? summary : placeholder)
                    .font(hasSelection ? .callout.weight(.semibold) : .callout)
                    .foregroundStyle(hasSelection ? .primary : .secondary)
                Spacer()
                Button(actionTitle, action: action)
                    .buttonStyle(.glassProminent)
                    .disabled(isActionDisabled)
                    .accessibilityHint(String(localized: "Asks for confirmation first (Command Delete)"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: Capsule())
        }
    }
}

enum SystemSettingsLinks {
    static let loginItems = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!
    static let automation = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
}
