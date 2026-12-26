import Foundation

/// Makes zip archives with the tools that come with macOS.
enum Archiver {
    /// Puts `items` in a new archive in `folder`. `problem` is what went wrong,
    /// if anything. There can still be an archive, without the items it names.
    static func compress(_ items: Set<URL>, into folder: URL) async -> (archive: URL?, problem: String?) {
        // A folder brings along everything in it.
        let items = items.filter { item in !items.contains { $0 != item && item.path.hasPrefix($0.path + "/") } }
            .sorted { $0.path < $1.path }
        guard let first = items.first else { return (nil, nil) }

        if items.count == 1 {
            let archive = freeArchive(named: first.deletingPathExtension().lastPathComponent, in: folder)
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: first.path, isDirectory: &isFolder)
            let result = await ProcessRunner.run(
                "/usr/bin/ditto",
                // For a file, "--keepParent" would add the folder it's in.
                arguments: ["-c", "-k", "--sequesterRsrc"] + (isFolder.boolValue ? ["--keepParent"] : []) + [first.path, archive.path]
            )
            return (archive, result.exitCode == 0 ? nil : explanation(result))
        }

        // Items can come from several expanded folders and share a name, so
        // `zip` gets their paths from the closest folder that holds them all.
        let base = closestCommonFolder(of: items)
        let archive = freeArchive(named: "Archive", in: folder)
        let result = await ProcessRunner.run(
            "/usr/bin/zip",
            // "./" keeps a name that starts with a dash from being read as an option.
            arguments: ["-r", "-y", archive.path]
                + items.map { "./" + $0.pathComponents.dropFirst(base.count).joined(separator: "/") },
            currentDirectory: URL(fileURLWithPath: NSString.path(withComponents: base))
        )
        // Skips items it can't find or read, and may still report success.
        let warnings = ["name not matched: ", "could not open for reading: "]
        let skipped = (result.stdout + "\n" + result.stderr).split(separator: "\n").compactMap { line -> String? in
            guard let warning = warnings.first(where: { line.contains("zip warning: " + $0) }),
                  let end = line.firstRange(of: warning)?.upperBound else { return nil }
            let path = String(line[end...])
            return "“\(path.hasPrefix("./") ? String(path.dropFirst(2)) : path)”"
        }
        if !skipped.isEmpty { return (archive, "These couldn’t be found or read, so they were left out: " + skipped.joined(separator: ", ")) }
        return (archive, result.exitCode == 0 ? nil : explanation(result))
    }

    private static func explanation(_ result: ProcessResult) -> String {
        // zip explains some failures on stdout.
        let message = result.stderr.isEmpty ? result.stdout : result.stderr
        return message.isEmpty ? "Unknown error" : message
    }

    /// The path components that the folders of all the items start with.
    private static func closestCommonFolder(of items: [URL]) -> [String] {
        items.map { $0.deletingLastPathComponent().pathComponents }.reduce(nil as [String]?) { common, folder in
            guard let common else { return folder }
            return zip(common, folder).prefix { $0 == $1 }.map(\.0)
        } ?? []
    }

    private static func freeArchive(named name: String, in folder: URL) -> URL {
        var archive = folder.appendingPathComponent("\(name).zip")
        var number = 2
        while archive.itemExists {
            archive = folder.appendingPathComponent("\(name) \(number).zip")
            number += 1
        }
        return archive
    }
}
