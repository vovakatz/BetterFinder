import Foundation

extension URL {
    var displayName: String {
        FileManager.default.displayName(atPath: path(percentEncoded: false))
    }

    nonisolated var isDirectory: Bool {
        (try? resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    nonisolated var isPackage: Bool {
        (try? resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
    }

    /// Compares paths, since `==` treats a folder's URL with and without a
    /// trailing slash as different.
    func isSameLocation(as other: URL) -> Bool {
        standardizedFileURL.path == other.standardizedFileURL.path
    }

    /// Whether something is at this path. Unlike `fileExists(atPath:)`, this
    /// doesn't follow a symlink, so a broken link still counts.
    nonisolated var itemExists: Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    /// False on a server's disk.
    nonisolated var isOnLocalDisk: Bool {
        (try? resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
    }

    /// The path with symlinks in the parent folders resolved, but not in the
    /// item itself, so a link and its target stay different items.
    nonisolated var pathWithResolvedParent: String {
        (deletingLastPathComponent().fullyResolvedPath as NSString).appendingPathComponent(lastPathComponent)
    }

    /// The path with every symlink resolved and names cased as they are on disk.
    nonisolated var fullyResolvedPath: String {
        let resolved = resolvingSymlinksInPath()
        return (try? resolved.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? resolved.path
    }

    /// Whether this is `ancestor` itself or something inside it.
    nonisolated func isSameOrInside(_ ancestor: URL) -> Bool {
        let path = pathWithResolvedParent
        let ancestorPath = ancestor.pathWithResolvedParent
        return path == ancestorPath || path.hasPrefix(ancestorPath + "/")
    }
}
