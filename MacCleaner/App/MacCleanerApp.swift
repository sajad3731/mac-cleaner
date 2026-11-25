import AppKit
import MacCleanerCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var appState: AppState?
    var openMainWindowAction: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        appState?.applyDockIconPolicy()
        NSWindow.allowsAutomaticWindowTabbing = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            MenuBarDropInstaller.installIfNeeded { urls in
                self?.appState?.handleDroppedFileURLs(urls)
                self?.openMainWindowAction?()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        appState?.refreshSystemState()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        appState?.handleDroppedFileURLs(urls)
        openMainWindowAction?()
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

                Button(appState.selectedSection == .cleanup
                       ? String(localized: "Clean Selected")
                       : String(localized: "Uninstall Selected")) {
                    appState.triggerPrimaryDestructiveAction()
                }
                .keyboardShortcut(.delete, modifiers: .command)

                Button(String(localized: "Search")) {
                    appState.selectedSection = .uninstaller
                    appState.searchFocusRequestID = UUID()
                }
                .keyboardShortcut("f", modifiers: .command)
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
