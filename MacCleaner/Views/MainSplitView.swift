import SwiftUI
import UniformTypeIdentifiers

struct MainSplitView: View {
    @Bindable var appState: AppState
    @State private var isDropTargeted = false

    var body: some View {
        NavigationSplitView {
            List(SidebarSection.allCases, selection: $appState.selectedSection) { section in
                switch section {
                case .cleanup:
                    Label(String(localized: "Cleanup"), systemImage: "sparkles")
                        .tag(SidebarSection.cleanup)
                case .uninstaller:
                    Label(String(localized: "Uninstaller"), systemImage: "shippingbox")
                        .tag(SidebarSection.uninstaller)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 260)
        } detail: {
            Group {
                switch appState.selectedSection {
                case .cleanup:
                    CleanupView(appState: appState)
                case .uninstaller:
                    UninstallerView(appState: appState)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                if appState.isDryRun {
                    ToolbarItem(placement: .status) {
                        Label(String(localized: "Dry Run"), systemImage: "eye")
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .glassEffect(.regular, in: Capsule())
                            .accessibilityLabel(String(localized: "Dry run mode active. No files will be deleted."))
                    }
                }
            }
        }
        .sheet(isPresented: $appState.showFDAOnboardingSheet) {
            FullDiskAccessSheet(appState: appState)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            loadFileURLs(from: providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
    }

    private func loadFileURLs(from providers: [NSItemProvider]) -> Bool {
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
                    appState.handleDroppedFileURLs([url])
                }
            }
        }
        return true
    }
}
