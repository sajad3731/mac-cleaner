import AppKit
import Foundation

@MainActor
final class StatusItemDropOverlayView: NSView {
    weak var targetButton: NSButton?
    var onDropAppURLs: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        targetButton?.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        targetButton?.rightMouseDown(with: event)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = extractAppURLs(from: sender.draggingPasteboard)
        return urls.isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = extractAppURLs(from: sender.draggingPasteboard)
        return urls.isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = extractAppURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onDropAppURLs?(urls)
        return true
    }

    private func extractAppURLs(from pasteboard: NSPasteboard) -> [URL] {
        guard let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return urls.filter { $0.pathExtension.lowercased() == "app" }
    }
}

@MainActor
enum MenuBarDropInstaller {
    private static var installedWindowNumbers: Set<Int> = []

    static func installIfNeeded(onDropAppURLs: @escaping @MainActor ([URL]) -> Void) {
        for window in NSApp.windows {
            let className = NSStringFromClass(type(of: window))
            guard className.contains("StatusBarWindow"),
                  !installedWindowNumbers.contains(window.windowNumber),
                  let contentView = window.contentView else {
                continue
            }

            let button = findButton(in: contentView)
            let overlay = StatusItemDropOverlayView(frame: contentView.bounds)
            overlay.autoresizingMask = [.width, .height]
            overlay.targetButton = button
            overlay.onDropAppURLs = onDropAppURLs
            contentView.addSubview(overlay)
            installedWindowNumbers.insert(window.windowNumber)
        }
    }

    private static func findButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton {
            return button
        }
        for subview in view.subviews {
            if let found = findButton(in: subview) {
                return found
            }
        }
        return nil
    }
}
