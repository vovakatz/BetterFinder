import Foundation
import AppKit

/// Source of truth for the tag catalog and per-file tag I/O.
///
/// Finder keeps the list of tags, and users manage it there (Settings → Tags).
/// Only the names of its sidebar favorites are always in its preferences, so
/// the colors of custom tags come from the files that have them.
@Observable
final class TagService {
    static let shared = TagService()

    /// Every known tag name → its color.
    private(set) var catalog: [String: TagColor] = [:]

    /// All known tags sorted by name. Used by the picker for autocomplete.
    private(set) var availableTags: [FileTag] = []

    /// Sidebar favorites in order. `nil` entries represent separators
    /// (Finder stores empty strings as separators in `FavoriteTagNames`).
    private(set) var favoriteTags: [FileTag?] = []

    /// Tags seen on files, with the last color each of them had.
    @ObservationIgnored private var seenTags: [String: TagColor]
    private static let seenTagsKey = "seenTagColors"

    @MainActor
    private init() {
        let saved = UserDefaults.standard.dictionary(forKey: Self.seenTagsKey) as? [String: Int] ?? [:]
        seenTags = saved.compactMapValues(TagColor.init)
        loadCatalog()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @MainActor
    @objc private func appDidBecomeActive() {
        loadCatalog()
    }

    /// Fills in the colors of tags that were saved without one, and remembers
    /// the others for the sidebar and the tag menus.
    func resolve(_ tags: [FileTag]) -> [FileTag] {
        for tag in tags where tag.color != .none { remember(tag) }
        return fillingInColors(tags)
    }

    private func fillingInColors(_ tags: [FileTag]) -> [FileTag] {
        tags.map { $0.color == .none ? FileTag(name: $0.name, color: catalog[$0.name] ?? .none) : $0 }
    }

    private func remember(_ tag: FileTag) {
        guard catalog[tag.name] != tag.color, seenTags[tag.name] != tag.color else { return }
        seenTags[tag.name] = tag.color
        UserDefaults.standard.set(seenTags.mapValues(\.rawValue), forKey: Self.seenTagsKey)
        loadCatalog()
    }

    private func loadCatalog() {
        let defaults = UserDefaults(suiteName: "com.apple.finder")

        var newCatalog = Self.defaultCatalog.merging(seenTags) { $1 }
        // Not every version of macOS has this: array of dicts with at least
        // keys "n" (name, String) and "l" (color index, Int 0–7).
        if let rawTags = defaults?.array(forKey: "Tags") as? [[String: Any]] {
            for entry in rawTags {
                guard let name = entry["n"] as? String, !name.isEmpty else { continue }
                newCatalog[name] = (entry["l"] as? Int).flatMap(TagColor.init) ?? TagColor.none
            }
        }

        // FavoriteTagNames: ordered array of strings. Empty strings act as
        // separators in Finder's sidebar; we treat them the same.
        var favoriteNames = defaults?.array(forKey: "FavoriteTagNames") as? [String] ?? []
        if favoriteNames.isEmpty { favoriteNames = Self.defaultCatalog.keys.sorted() }

        catalog = newCatalog
        availableTags = newCatalog
            .map { FileTag(name: $0.key, color: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        favoriteTags = favoriteNames.map { name in
            name.isEmpty ? nil : FileTag(name: name, color: newCatalog[name] ?? .none)
        }
    }

    // MARK: - Per-URL tag I/O

    /// Reads tags for a single URL. Returns `[]` for non-local volumes,
    /// missing files, or any error (callers cannot meaningfully recover
    /// from a per-URL read failure).
    func tags(for url: URL) -> [FileTag] {
        guard url.isFileURL else { return [] }
        return fillingInColors(TagAttribute.read(from: url))
    }

    /// The names of the tags that every one of `urls` has.
    func namesOnAll(of urls: Set<URL>) -> Set<String> {
        var names: Set<String>?
        // Usually the first file settles it, however many are selected.
        for url in urls where names?.isEmpty != true {
            let found = Set(tags(for: url).map(\.name))
            names = names?.intersection(found) ?? found
        }
        return names ?? []
    }

    /// Writes a tag set to a list of URLs.
    ///
    /// Each URL is attempted independently. On any failure, throws
    /// `TagWriteError` containing the per-URL outcomes so callers can
    /// update in-memory state for the URLs that did succeed.
    @MainActor
    func setTags(_ tags: [FileTag], on urls: [URL]) throws {
        var failures: [(URL, Error)] = []
        var successes: [URL] = []

        for url in urls {
            // Non-local volumes silently fail to write tags. Detect and
            // surface as a recognizable error.
            let isLocal = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) ?? false
            guard url.isFileURL && isLocal else {
                failures.append((url, TagIOError.unsupportedVolume))
                continue
            }

            do {
                try TagAttribute.write(tags, to: url)
                successes.append(url)
            } catch {
                failures.append((url, error))
            }
        }

        // New ones too, so the picker suggests them.
        if !successes.isEmpty {
            for tag in tags where catalog[tag.name] == nil { remember(tag) }
        }

        if !failures.isEmpty {
            throw TagWriteError(successes: successes, failures: failures)
        }
    }

    /// Saves an edit made to one list of tags shown for all of `urls`. Adds or
    /// removes only the tags that differ between `old` and `new`, so each file
    /// keeps the ones that only it has. Tries every file before throwing.
    @MainActor
    func applyEdit(from old: [FileTag], to new: [FileTag], on urls: [URL]) throws {
        let oldNames = Set(old.map(\.name)), newNames = Set(new.map(\.name))
        let added = new.filter { !oldNames.contains($0.name) }
        let removed = oldNames.subtracting(newNames)
        guard !added.isEmpty || !removed.isEmpty else { return }

        var successes: [URL] = []
        var failures: [(URL, Error)] = []
        for url in urls {
            let current = tags(for: url)
            var updated = current.filter { !removed.contains($0.name) }
            for tag in added where !updated.contains(where: { $0.name == tag.name }) { updated.append(tag) }
            if updated != current {
                do {
                    try setTags(updated, on: [url])
                } catch let error as TagWriteError {
                    failures += error.failures
                    continue
                }
            }
            successes.append(url)
        }
        if !failures.isEmpty { throw TagWriteError(successes: successes, failures: failures) }
    }

    /// Toggle behaviour: if every URL has the tag, removes it from all;
    /// otherwise adds it to every URL that doesn't have it. Tries every file
    /// before throwing.
    @MainActor
    func toggle(_ tag: FileTag, on urls: [URL]) throws {
        let allHave = urls.allSatisfy { url in tags(for: url).contains { $0.name == tag.name } }
        try applyEdit(from: allHave ? [tag] : [], to: allHave ? [] : [tag], on: urls)
    }

    /// Finder's seven standard tags.
    private static let defaultCatalog: [String: TagColor] = [
        "Red":    .red,
        "Orange": .orange,
        "Yellow": .yellow,
        "Green":  .green,
        "Blue":   .blue,
        "Purple": .purple,
        "Gray":   .gray,
    ]
}

enum TagIOError: LocalizedError {
    case unsupportedVolume

    var errorDescription: String? { "Tags can’t be saved on this disk." }
}

struct TagWriteError: LocalizedError {
    let successes: [URL]
    let failures: [(URL, Error)]

    /// Says for each file what went wrong.
    var messages: [String] {
        failures
            .map { url, error in
                let name = "“\(url.lastPathComponent)”", reason = error.localizedDescription
                // Most of the system's explanations name the file.
                return reason.contains(name) ? reason : "\(name): \(reason)"
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var errorDescription: String? { messages.joined(separator: "\n") }
}
