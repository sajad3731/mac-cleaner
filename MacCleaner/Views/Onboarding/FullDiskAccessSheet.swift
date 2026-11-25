import AppKit
import MacCleanerCore
import SwiftUI

struct FullDiskAccessSheet: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 32))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Full Disk Access"))
                        .font(.title2.weight(.semibold))
                    Text(String(localized: "Optional permission for protected folders"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Text(
                String(
                    localized: "Mac Cleaner can scan standard caches and logs immediately. To inspect protected locations such as Mail Downloads, Safari data, and app Containers, grant Full Disk Access in System Settings."
                )
            )
            .font(.body)
            .fixedSize(horizontal: false, vertical: true)

            if appState.hasFullDiskAccess {
                Label(String(localized: "Full Disk Access is now granted."), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.callout.weight(.medium))
            }

            HStack {
                if appState.hasFullDiskAccess {
                    Button(String(localized: "Open System Settings")) {
                        appState.settings.didShowFDAOnboarding = true
                        NSWorkspace.shared.open(PermissionsService.fullDiskAccessSettingsURL)
                    }
                    .buttonStyle(.glass)

                    Spacer()

                    Button(String(localized: "Done")) {
                        appState.settings.didShowFDAOnboarding = true
                        dismiss()
                    }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(String(localized: "Continue Without Full Access")) {
                        appState.settings.didShowFDAOnboarding = true
                        dismiss()
                    }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    Button(String(localized: "Open System Settings")) {
                        appState.settings.didShowFDAOnboarding = true
                        NSWorkspace.shared.open(PermissionsService.fullDiskAccessSettingsURL)
                    }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 460)
        .onExitCommand {
            appState.settings.didShowFDAOnboarding = true
            dismiss()
        }
    }
}
