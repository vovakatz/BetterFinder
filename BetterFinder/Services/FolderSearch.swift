import Foundation
import os

/// What's typed in the search field. `*` stands for any text and `?` for any
/// character. Without those, it matches names that contain it.
nonisolated struct NamePattern: Sendable {
    /// Nil if it's blank, which matches everything.
    private let expression: NSRegularExpression?

    init(_ text: String) {
        let text = Self.normalized(text.trimmingCharacters(in: .whitespaces))
        guard !text.isEmpty else { expression = nil; return }
        let isWhole = text.contains("*") || text.contains("?")
        let escaped = NSRegularExpression.escapedPattern(for: text)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        // Everything special is escaped, so this always compiles.
        expression = try? NSRegularExpression(
            pattern: isWhole ? "\\A\(escaped)\\z" : escaped,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        )
    }

    var isBlank: Bool { expression == nil }

    func matches(_ name: String) -> Bool {
        guard let expression else { return true }
        let name = Self.normalized(name)
        return expression.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    /// Some disks store é as an e and an accent.
    private static func normalized(_ text: String) -> String { text.precomposedStringWithCanonicalMapping }
}

/// Looks for items by name in a folder and everything under it. Goes through
/// the files itself, since Spotlight leaves out some folders and disks.
nonisolated struct FolderSearch: Sendable {
    struct Update: Sendable {
        /// Everything found so far.
        var files: [ListedFile] = []
        var foundTooMany = false
        var isComplete = false
    }

    static let defaultLimit = 10_000

    let folder: URL
    let pattern: NamePattern
    let includesHidden: Bool
    let order: SortCriteria
    /// The nearest ones are found first, so those are kept.
    var limit = defaultLimit

    /// Ends after an update that's complete. Stops if nobody listens anymore.
    func updates() -> AsyncStream<Update> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let isCancelled = OSAllocatedUnfairLock(initialState: false)
            continuation.onTermination = { _ in isCancelled.withLock { $0 = true } }
            DispatchQueue.global(qos: .userInitiated).async {
                run(isCancelled: { isCancelled.withLock { $0 } }) { continuation.yield($0) }
                continuation.finish()
            }
        }
    }

    private func run(isCancelled: () -> Bool, report: (Update) -> Void) {
        let excluded = Self.excludedFolders(from: folder)
        var update = Update()
        var reported = (count: 0, date: Date.now)
        // One level after the other.
        var folders = [folder]
        while !folders.isEmpty, !update.foundTooMany {
            var next: [URL] = []
            for start in stride(from: 0, to: folders.count, by: 64) {
                if isCancelled() { return }
                let batch = Array(folders[start..<min(start + 64, folders.count)])
                let results = OSAllocatedUnfairLock(initialState: [(files: [ListedFile], folders: [URL])](repeating: ([], []), count: batch.count))
                DispatchQueue.concurrentPerform(iterations: batch.count) { index in
                    let result = autoreleasepool { look(in: batch[index], excluding: excluded) }
                    results.withLock { $0[index] = result }
                }
                for result in results.withLock({ $0 }) {
                    update.files += result.files
                    next += result.folders
                }
                if update.files.count > limit {
                    update.files.removeLast(update.files.count - limit)
                    update.foundTooMany = true
                    break
                }
                if update.files.count > reported.count, Date.now.timeIntervalSince(reported.date) > 0.3 {
                    var sorted = update
                    sorted.files = order.sort(update.files)
                    report(sorted)
                    reported = (update.files.count, .now)
                }
            }
            folders = next
        }
        update.files = order.sort(update.files)
        update.isComplete = true
        report(update)
    }

    private func look(in folder: URL, excluding excluded: Set<String>) -> (files: [ListedFile], folders: [URL]) {
        let contents = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: includesHidden ? [] : [.skipsHiddenFiles]
        )
        var files: [ListedFile] = []
        var folders: [URL] = []
        for url in contents ?? [] {
            if pattern.matches(url.lastPathComponent), let file = ListedFile(of: url) { files.append(file) }
            // Links are left out, or this could go around in circles.
            if url.isDirectory, !url.isPackage, !excluded.contains(url.path) { folders.append(url) }
        }
        return (files, folders)
    }

    /// Folders to stay out of, unless the search starts in one.
    private static func excludedFolders(from folder: URL) -> Set<String> {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
        let excluded = [
            // Has everything on the startup disk a second time.
            "/System/Volumes",
            // Other disks.
            "/Volumes", "/dev",
            // macOS asks for permission for each app that has files here.
            library + "/Containers", library + "/Group Containers",
        ]
        return Set(excluded.filter { folder.path != $0 && !folder.path.hasPrefix($0 + "/") })
    }
}
