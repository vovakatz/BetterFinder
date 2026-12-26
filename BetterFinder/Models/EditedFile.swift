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
        try Self.write(text, to: Self.linkTarget(of: url))
        savedText = text
        acceptChangeOnDisk()
    }

    /// Changes only what's in the file. An atomic write would replace it with a
    /// new one that has no tags or other attributes.
    private static func write(_ text: String, to file: URL) throws {
        guard file.itemExists else {
            try text.write(to: file, atomically: true, encoding: .utf8)
            return
        }
        let fileManager = FileManager.default
        let folder = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        defer { try? fileManager.removeItem(at: folder) }
        let newFile = folder.appendingPathComponent(file.lastPathComponent)
        try text.write(to: newFile, atomically: false, encoding: .utf8)
        _ = try fileManager.replaceItemAt(file, withItemAt: newFile)
    }

    /// The file that `url` leads to if it's a symlink, even if that file is gone.
    private nonisolated static func linkTarget(of url: URL) -> URL {
        var file = url
        // A chain longer than this is a loop, which macOS gives up on too.
        for _ in 0..<32 {
            guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: file.path) else { break }
            file = URL(fileURLWithPath: path, relativeTo: file.deletingLastPathComponent().resolvingSymlinksInPath()).absoluteURL
        }
        return file
    }

    /// For a symlink, the date of the file it leads to.
    nonisolated static func modificationDate(of url: URL) -> Date? {
        // Not URL.resourceValues, which can return a cached date.
        (try? FileManager.default.attributesOfItem(atPath: linkTarget(of: url).path))?[.modificationDate] as? Date
    }
}
