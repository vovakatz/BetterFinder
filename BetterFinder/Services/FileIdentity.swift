import Foundation

/// Identifies an item on disk whatever its path looks like, so it can be
/// recognized despite differences in case, Unicode form, or symlinked parents.
nonisolated struct FileIdentity: Hashable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let kind: mode_t

    /// Nil if there is nothing at `url`. Doesn't follow a symlink.
    init?(of url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        self.init(info)
    }

    fileprivate init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        kind = info.st_mode & S_IFMT
    }

    /// The items at `urls` and every folder that contains one of them.
    static func withAncestors(of urls: [URL]) -> Set<FileIdentity> {
        var identities: Set<FileIdentity> = []
        var visited: Set<String> = []

        for url in urls {
            if let identity = FileIdentity(of: url) { identities.insert(identity) }

            let unresolved = url.deletingLastPathComponent()
            guard visited.insert(unresolved.path).inserted else { continue }
            var folder = unresolved.resolvingSymlinksInPath()
            while true {
                if let identity = FileIdentity(of: folder) { identities.insert(identity) }
                let parent = folder.deletingLastPathComponent()
                if folder.path == "/" || parent.path == folder.path { break }
                folder = parent
            }
        }

        return identities
    }
}

/// An item's identity along with its size and modification date, to tell
/// whether it has been changed or replaced since.
nonisolated struct FileVersion: Equatable, Sendable {
    private let identity: FileIdentity
    private let size: off_t
    private let seconds: Int
    private let nanoseconds: Int

    /// Nil if there is nothing at `url`. Doesn't follow a symlink.
    init?(of url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        identity = FileIdentity(info)
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}
