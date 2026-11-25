import AppKit
import MacCleanerCore
import SwiftUI
import UniformTypeIdentifiers

struct MenuBarPanelView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 12) {
                diskSpaceCard
                lastScanCard
                Divider()
                actionLinks
            }
            .padding(14)
        }
        .frame(width: 300)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.tint.opacity(0.08))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    }
                    .padding(6)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onAppear {
            appState.refreshSystemState()
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
            guard !fileProviders.isEmpty else { return false }
            for provider in fileProviders {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let directURL = item as? URL {
                        url = directURL
                    } else {
                        url = nil
                    }
                    guard let url else { return }
                    Task { @MainActor in
                        appState.handleDroppedFileURLs([url], openWindow: openWindow)
                    }
                }
            }
            return true
        }
    }

    private var diskSpaceCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(String(localized: "Startup Disk"), systemImage: "internaldrive")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let capacity = appState.diskCapacity {
                    Text(String(localized: "\(capacity.availableBytes.formatted(.byteCount(style: .file))) free"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                } else {
                    Text(String(localized: "Unavailable"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let capacity = appState.diskCapacity {
                ProgressView(value: capacity.usedFraction)
                    .progressViewStyle(.linear)
                    .accessibilityLabel(String(localized: "Startup disk usage"))
                    .accessibilityValue(
                        String(localized: "\(capacity.availableBytes.formatted(.byteCount(style: .file))) available")
                    )
            }
        }
        .padding(10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
    }

    private var lastScanCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    if let bytes = appState.lastScanJunkBytes {
                        Text(bytes.formatted(.byteCount(style: .file)))
                            .font(.title3.weight(.semibold))
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .accessibilityLabel(String(localized: "Last scan found \(bytes.formatted(.byteCount(style: .file)))"))
                    } else {
                        Text(String(localized: "No scan yet"))
                            .font(.subheadline.weight(.medium))
                    }

                    if let date = appState.lastScanDate {
                        Text(date.formatted(.relative(presentation: .named)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(String(localized: "Run a scan to inspect caches and logs"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button {
                    appState.pendingCleanupScan = true
                    appState.openMainWindow(using: openWindow, section: .cleanup)
                } label: {
                    Label(String(localized: "Scan"), systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .accessibilityHint(String(localized: "Opens the main window and starts scanning for junk files"))

                Button {
                    appState.pendingCleanupConfirmation = true
                    appState.openMainWindow(using: openWindow, section: .cleanup)
                } label: {
                    Text(String(localized: "Clean"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled((appState.lastScanJunkBytes ?? 0) <= 0)
                .accessibilityHint(String(localized: "Opens cleanup confirmation in the main window"))
            }
        }
        .padding(10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
    }

    private var actionLinks: some View {
        VStack(alignment: .leading, spacing: 4) {
            menuButton(String(localized: "Uninstall an app…"), systemImage: "shippingbox") {
                appState.openMainWindow(using: openWindow, section: .uninstaller)
            }

            menuButton(String(localized: "Open Mac Cleaner"), systemImage: "macwindow") {
                appState.openMainWindow(using: openWindow)
            }

            menuButton(String(localized: "Settings…"), systemImage: "gearshape") {
                NSApp?.activate(ignoringOtherApps: true)
                openSettings()
            }

            Divider()
                .padding(.vertical, 2)

            menuButton(String(localized: "Quit"), systemImage: "power") {
                NSApp?.terminate(nil)
            }
        }
    }

    private func menuButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        MenuBarActionRow(title: title, systemImage: systemImage, action: action)
    }
}

private struct MenuBarActionRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .frame(width: 18, alignment: .center)
                    .accessibilityHidden(true)
                Text(title)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
