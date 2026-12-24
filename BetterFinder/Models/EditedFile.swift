import Foundation

/// The text being edited in the Preview panel, and the file it came from.
/// It always saves to that file, whatever is selected by then.
@Observable
final class EditedFile {
    let url: URL
    var text: String
    private var savedText: String
    /// The file's modification date when it was last read or saved.
    private var knownDate: Date?

    /// `date` must be read before the text, so a change in between is noticed.
    init(url: URL, text: String, date: Date?) {
        self.url = url
        self.text = text
        self.savedText = text
        self.knownDate = date
    }

    var name: String { url.lastPathComponent }

    var hasChanges: Bool { text != savedText }

    /// Whether something else has written to the file. False if it's gone,
    /// since saving then can't overwrite anything.
    var isChangedOnDisk: Bool {
        guard let date = Self.modificationDate(of: url) else { return false }
        return date != knownDate
    }

    /// Stops `isChangedOnDisk` from reporting the change that's there now.
    func acceptChangeOnDisk() {
        knownDate = Self.modificationDate(of: url)
    }

    /// Writes to the file even if it has changed on disk.
    func save() throws {
        let text = text
        try text.write(to: url, atomically: true, encoding: .utf8)
        savedText = text
        acceptChangeOnDisk()
    }

    nonisolated static func modificationDate(of url: URL) -> Date? {
        // Not URL.resourceValues, which can return a cached date.
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
