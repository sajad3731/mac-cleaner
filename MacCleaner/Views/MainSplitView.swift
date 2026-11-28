import SwiftUI
import UniformTypeIdentifiers

struct MainSplitView: View {
    @Bindable var appState: AppState
    @State private var isDropTargeted = false

    var body: some View {
        NavigationSplitView {
            List(selection: $appState.selectedSection) {
                ForEach(SidebarGroup.allCases) { group in
                    Section(group.title) {
                        ForEach(group.sections) { section in
                            Label(section.title, systemImage: section.systemImage)
                                .tag(section)
                        }
                    }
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
                case .trashBins:
                    TrashBinsView(appState: appState)
                case .appUpdater:
                    AppUpdaterView(appState: appState)
                case .loginItems:
                    LoginItemsView(appState: appState)
                case .backgroundItems:
                    BackgroundItemsView(appState: appState)
                case .appPermissions:
                    AppPermissionsView(appState: appState)
                case .malware:
                    MalwareView(appState: appState)
                case .privacy:
                    PrivacyView(appState: appState)
                case .maintenance:
                    MaintenanceView(appState: appState)
                case .performance:
                    PerformanceView(appState: appState)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                if appState.isDryRun {
                    ToolbarItem(placement: .status) {
                        HStack(spacing: 5) {
                            Image(systemName: "eye")
                                .accessibilityHidden(true)
                            Text(String(localized: "Dry Run"))
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .help(String(localized: "Dry run mode active. No files will be deleted."))
                        .accessibilityElement(children: .ignore)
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
                    .accessibilityHidden(true)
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
