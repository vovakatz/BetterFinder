import Foundation

/// The Locked checkbox in Finder's Get Info. It keeps even a file's owner from
/// deleting or moving it, but the owner can also turn it off.
nonisolated enum FileLock {
    struct Unlocked {
        let url: URL
        fileprivate let flags: UInt32
    }

    private static let locks = UInt32(UF_IMMUTABLE | UF_APPEND)

    static func isLocked(_ url: URL, orContents: Bool = false) -> Bool {
        if lockedFlags(of: url) != nil { return true }
        return orContents && contents(of: url).contains { lockedFlags(of: $0) != nil }
    }

    /// Returns what was unlocked, for locking it again if need be.
    static func unlock(_ url: URL, andContents: Bool = false) -> [Unlocked] {
        var unlocked: [Unlocked] = []
        func unlock(_ url: URL) {
            guard let flags = lockedFlags(of: url), lchflags(url.path, flags & ~locks) == 0 else { return }
            unlocked.append(Unlocked(url: url, flags: flags))
        }
        unlock(url)
        if andContents { contents(of: url).forEach(unlock) }
        return unlocked
    }

    static func lockAgain(_ items: [Unlocked]) {
        for item in items where item.url.itemExists { lchflags(item.url.path, item.flags) }
    }

    /// Nil if it isn't locked. For a link, this is about the link itself.
    private static func lockedFlags(of url: URL) -> UInt32? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_flags & locks != 0 else { return nil }
        return info.st_flags
    }

    private static func contents(of url: URL) -> AnySequence<URL> {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else { return AnySequence([]) }
        return AnySequence(items.lazy.compactMap { $0 as? URL })
    }
}
