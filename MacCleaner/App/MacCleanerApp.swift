import AppKit
import MacCleanerCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var appState: AppState? {
        didSet { deliverPendingURLs() }
    }
    var openMainWindowAction: (() -> Void)? {
        didSet { deliverPendingURLs() }
    }
    /// "Open With" on a cold launch arrives before the window has set `appState`.
    private var pendingURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        appState?.applyDockIconPolicy()
        NSWindow.allowsAutomaticWindowTabbing = false
        if appState?.settings.showDockIcon ?? true {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        appState?.refreshSystemState()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        pendingURLs.append(contentsOf: urls)
        deliverPendingURLs()
    }

    private func deliverPendingURLs() {
        guard !pendingURLs.isEmpty, let appState, let openMainWindowAction else { return }
        let urls = pendingURLs
        pendingURLs.removeAll()
        appState.handleDroppedFileURLs(urls)
        openMainWindowAction()
    }
}

@main
struct MacCleanerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window(String(localized: "Mac Cleaner"), id: "main") {
            MainSplitView(appState: appState)
                .frame(minWidth: 780, minHeight: 540)
                .onAppear {
                    appDelegate.appState = appState
                    appDelegate.openMainWindowAction = { [openWindow] in
                        openWindow(id: "main")
                        NSApp?.activate(ignoringOtherApps: true)
                    }
                    appState.applyDockIconPolicy()
                }
        }
        .defaultSize(width: 960, height: 640)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .toolbar) {
                Button(String(localized: "Scan / Refresh")) {
                    appState.triggerScanOrRefresh()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!appState.canTriggerScanOrRefresh)

                Button(appState.selectedSection == .cleanup
                       ? String(localized: "Clean Selected")
                       : String(localized: "Uninstall Selected")) {
                    appState.triggerPrimaryDestructiveAction()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!appState.canTriggerPrimaryDestructiveAction)

                Button(String(localized: "Search")) {
                    appState.selectedSection = .uninstaller
                    appState.pendingSearchFocus = true
                    appState.searchFocusRequestID = UUID()
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(appState.isAnyModalPresented)
            }
        }

        MenuBarExtra {
            MenuBarPanelView(appState: appState)
        } label: {
            Image(systemName: "sparkles")
                .symbolRenderingMode(.monochrome)
                .accessibilityLabel(String(localized: "Mac Cleaner"))
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(appState: appState)
        }
    }
}
