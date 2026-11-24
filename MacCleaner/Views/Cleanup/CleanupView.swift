import MacCleanerCore
import SwiftUI

struct CleanupView: View {
    @Bindable var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 16) {
                Button {
                    appState.pendingCleanupScan = true
                } label: {
                    Label(String(localized: "Scan"), systemImage: "magnifyingglass")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 28)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .accessibilityLabel(String(localized: "Scan for junk and cache files"))

                if let capacity = appState.diskCapacity {
                    Text(
                        String(
                            localized: "Available on startup disk: \(capacity.availableBytes.formatted(.byteCount(style: .file)))"
                        )
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                }
            }

            Spacer()

            bottomGlassBar
        }
        .padding()
        .navigationTitle(String(localized: "Cleanup"))
    }

    private var bottomGlassBar: some View {
        GlassEffectContainer {
            HStack {
                Text(Int64(0).formatted(.byteCount(style: .file)) + " " + String(localized: "selected"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())

                Spacer()

                Button {
                    appState.pendingCleanupConfirmation = true
                } label: {
                    Text(String(localized: "Clean"))
                        .padding(.horizontal, 12)
                }
                .buttonStyle(.glassProminent)
                .disabled(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: Capsule())
        }
    }
}
