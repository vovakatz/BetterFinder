import Foundation
import AppKit

struct ClipboardEntry: Identifiable {
    let id = UUID()
    let urls: Set<URL>
    let isCut: Bool
    let timestamp: Date
}

/// Copied and cut files, kept in step with the system clipboard so they can be
/// pasted in other apps, and the other way around. All windows share one.
@Observable
final class ClipboardService {
    static let shared = ClipboardService()

    /// What was last copied or cut here, unless another app has used the
    /// clipboard since.
    private(set) var current: ClipboardEntry?
    private(set) var history: [ClipboardEntry] = []
    /// Another app put files on the clipboard. They're read only when pasted,
    /// because macOS may warn about apps that read the clipboard unasked.
    private var hasFilesFromElsewhere = false

    private let maxHistory = 50
    private let pasteboard: NSPasteboard
    /// The clipboard's `changeCount` when it was last looked at or written to.
    @ObservationIgnored private var seenChangeCount: Int?

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        refresh()
    }

    var canPaste: Bool { current != nil || hasFilesFromElsewhere }

    /// Notices what other apps have put on the clipboard.
    func refresh() {
        guard pasteboard.changeCount != seenChangeCount else { return }
        seenChangeCount = pasteboard.changeCount
        current = nil
        hasFilesFromElsewhere = pasteboard.types?.contains(.fileURL) == true
    }

    /// What Paste should paste now.
    func entryToPaste() -> ClipboardEntry? {
        refresh()
        guard hasFilesFromElsewhere else { return current }
        hasFilesFromElsewhere = false
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        // Finder refers to files by number, which `filePathURL` turns into a path.
        let files = Set(urls.compactMap(\.filePathURL))
        if !files.isEmpty { add(files, isCut: false) }
        return current
    }

    func setCopy(_ urls: Set<URL>) {
        add(urls, isCut: false)
        write(urls)
    }

    func setCut(_ urls: Set<URL>) {
        add(urls, isCut: true)
        write(urls)
    }

    func copyText(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        refresh()
    }

    func restore(_ entry: ClipboardEntry) {
        current = entry
        write(entry.urls)
    }

    /// Takes files that have been moved off the clipboard, unless something
    /// else was copied or cut meanwhile.
    func removeMoved(_ moved: Set<URL>, from entry: ClipboardEntry) {
        refresh()
        guard !moved.isEmpty, current?.id == entry.id else { return }
        let remaining = entry.urls.subtracting(moved)
        current = remaining.isEmpty ? nil : ClipboardEntry(urls: remaining, isCut: entry.isCut, timestamp: entry.timestamp)
        write(remaining)
    }

    func removeFromHistory(_ entry: ClipboardEntry) {
        history.removeAll { $0.id == entry.id }
        if current?.id == entry.id {
            current = nil
        }
    }

    func clearHistory() {
        history.removeAll()
        current = nil
    }

    private func add(_ urls: Set<URL>, isCut: Bool) {
        let entry = ClipboardEntry(urls: urls, isCut: isCut, timestamp: Date())
        current = entry
        history.insert(entry, at: 0)
        if history.count > maxHistory {
            history = Array(history.prefix(maxHistory))
        }
    }

    private func write(_ urls: Set<URL>) {
        pasteboard.clearContents()
        pasteboard.writeObjects(urls.map { $0 as NSURL })
        seenChangeCount = pasteboard.changeCount
        hasFilesFromElsewhere = false
    }
}
