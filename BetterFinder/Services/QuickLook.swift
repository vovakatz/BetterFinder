import AppKit
import QuickLookUI

/// A file as Quick Look gets it. For a link, that's the file it leads to, since
/// Quick Look only has an icon for the link itself.
final class QuickLookItem: NSObject, QLPreviewItem {
    let previewItemURL: URL!
    let previewItemTitle: String!

    init(_ file: URL) {
        previewItemURL = file.resolvingSymlinksInPath()
        previewItemTitle = file.displayName
    }
}

/// Shows the files selected in a window's active pane in the Quick Look panel,
/// and follows the selection while it's open.
final class QuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    weak var pane: FileListViewModel? {
        didSet { if pane !== oldValue, panel != nil { showSelection() } }
    }
    /// The panel, while it belongs to this window.
    private weak var panel: QLPreviewPanel?
    private var files: [URL] = []

    /// The panel then looks for the `WindowResponder` of the window in front.
    static func open() { QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil) }

    /// Returns false if it wasn't open.
    @discardableResult
    static func close() -> Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return false }
        panel.orderOut(nil)
        return true
    }

    func take(_ panel: QLPreviewPanel) {
        self.panel = panel
        panel.dataSource = self
        panel.delegate = self
        showSelection()
    }

    func leave(_ panel: QLPreviewPanel) {
        self.panel = nil
        panel.dataSource = nil
        panel.delegate = nil
    }

    private func showSelection() {
        guard let panel else { return }
        let files = withObservationTracking {
            pane?.quickLookURLs ?? []
        } onChange: {
            Task { @MainActor [weak self] in self?.showSelection() }
        }
        guard files != self.files || panel.currentPreviewItem == nil else { return }
        self.files = files
        panel.reloadData()
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { files.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        files.indices.contains(index) ? QuickLookItem(files[index]) : nil
    }

    /// With a single file, the arrow keys move the selection in the pane, as in
    /// Finder. With more, the panel uses them to go from one to the next.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        let arrows: [NSEvent.SpecialKey] = [.upArrow, .downArrow, .leftArrow, .rightArrow]
        guard event.type == .keyDown, files.count <= 1, let key = event.specialKey, arrows.contains(key),
              let window = pane?.hostWindow else { return false }
        // SwiftUI ignores events of other windows.
        let copy = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: event.modifierFlags, timestamp: event.timestamp,
            windowNumber: window.windowNumber, context: nil, characters: event.characters ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", isARepeat: event.isARepeat, keyCode: event.keyCode
        )
        if let copy { window.sendEvent(copy) }
        return true
    }
}
