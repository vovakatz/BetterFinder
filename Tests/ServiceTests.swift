import Foundation

private func run(
    _ operation: FileOperationProgress.Operation,
    _ source: URL,
    to destination: URL,
    replacing: Bool = false,
    isCancelled: @escaping @Sendable () -> Bool = { false },
    progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in }
) -> FileOperationResult {
    FileOperationService().execute(
        items: [TransferItem(source: source, destination: destination, replacing: replacing ? FileIdentity(of: destination) : nil)],
        operation: operation,
        isCancelled: isCancelled,
        progress: progress
    )
}

/// A flag the service's callbacks can share. The service calls them on one thread.
private final class Flag: @unchecked Sendable {
    nonisolated(unsafe) var isSet = false
    nonisolated init() {}
}

func hdiutil(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    check(process.terminationStatus == 0, "hdiutil \(arguments.first ?? "")")
}

/// Attaches a second disk at "volume" in the sandbox while `body` runs.
func withVolume(_ box: Sandbox, size: String = "10m", _ body: () async throws -> Void) async throws {
    let image = box.url("disk.dmg").path, mount = try box.folder("volume")
    try hdiutil(["create", "-quiet", "-size", size, "-fs", "APFS", "-volname", "bftests", image])
    try hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image])
    defer { try? hdiutil(["detach", "-quiet", "-force", mount.path]) }
    try await body()
}

/// Permissions, dates and extended attributes, as text that can be compared.
private func metadata(_ url: URL) -> String {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return "missing" }
    var list = [CChar](repeating: 0, count: 4096)
    let length = listxattr(url.path, &list, list.count, XATTR_NOFOLLOW)
    let names = length > 0 ? list[..<length].split(separator: 0).map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }.sorted() : []
    let mode = String(info.st_mode & 0o7777, radix: 8)
    return "\(mode) modified \(info.st_mtimespec.tv_sec) created \(info.st_birthtimespec.tv_sec) flags \(info.st_flags) \(names)"
}

/// A folder with a subfolder, both with their own permissions, tag and dates.
private func makeFolderWithMetadata(_ box: Sandbox) throws -> (outer: URL, inner: URL) {
    try box.file("src/outer/inner/file", "text"); try box.file("src/outer/other")
    let outer = box.url("src/outer"), inner = box.url("src/outer/inner")
    for (url, mode, days) in [(inner, 0o500, 200.0), (outer, 0o700, 100.0)] {
        check(setxattr(url.path, "com.apple.metadata:_kMDItemUserTags", "x", 1, 0, 0) == 0, "metadata: tagged")
        let date = Date(timeIntervalSince1970: 1_600_000_000 + days * 86400)
        try FileManager.default.setAttributes([.posixPermissions: mode, .creationDate: date.addingTimeInterval(-3600), .modificationDate: date], ofItemAtPath: url.path)
    }
    return (outer, inner)
}

func runServiceTests() async {
    await test("replace a file by copy") { box in
        let source = try box.file("src/a", "new")
        try box.file("dest/a", "old")
        let result = run(.copy, source, to: box.url("dest/a"), replacing: true)
        check(result.allSucceeded && result.completedSources == [source], "copy replace: succeeded")
        check(box.read("dest/a") == "new" && box.read("src/a") == "new", "copy replace: contents")
        check(box.names("dest") == ["a"], "copy replace: no leftovers")
    }

    await test("replace a file by move") { box in
        let source = try box.file("src/a", "new")
        try box.file("dest/a", "old")
        let result = run(.move, source, to: box.url("dest/a"), replacing: true)
        check(result.allSucceeded, "move replace: succeeded")
        check(box.read("dest/a") == "new" && box.names("src").isEmpty, "move replace: moved")
        check(box.names("dest") == ["a"], "move replace: no leftovers")
    }

    await test("replace a folder") { box in
        try box.file("src/f/new.txt"); try box.file("dest/f/old.txt")
        let result = run(.copy, box.url("src/f"), to: box.url("dest/f"), replacing: true)
        check(result.allSucceeded, "folder replace: succeeded")
        check(box.names("dest/f") == ["new.txt"] && box.names("dest") == ["f"], "folder replace: swapped whole")
    }

    await test("unexpected existing item") { box in
        let source = try box.file("src/a", "new")
        try box.file("dest/a", "old")
        let result = run(.move, source, to: box.url("dest/a"))
        check(result.errors.count == 1 && result.completedSources.isEmpty, "late conflict: reported")
        check(box.read("dest/a") == "old" && box.read("src/a") == "new", "late conflict: both intact")
    }

    await test("folder replace that fails") { box in
        try box.file("src/f/1"); try box.file("src/f/2")
        try box.file("dest/f/old.txt", "old")
        try box.chmod("src/f/2", 0)
        let result = run(.copy, box.url("src/f"), to: box.url("dest/f"), replacing: true)
        check(result.errors.count == 1, "failed replace: reported")
        check(box.names("dest/f") == ["old.txt"] && box.read("dest/f/old.txt") == "old", "failed replace: old folder restored")
        check(box.names("dest") == ["f"], "failed replace: no leftovers")
    }

    await test("folder replace that is cancelled") { box in
        try box.file("src/f/1"); try box.file("src/f/2")
        try box.file("dest/f/old.txt", "old")
        let started = Flag()
        let result = run(.copy, box.url("src/f"), to: box.url("dest/f"), replacing: true,
                         isCancelled: { started.isSet },
                         progress: { if $0.completedUnitCount > 0 { started.isSet = true } })
        check(result.completedSources.isEmpty, "cancelled replace: not completed")
        check(box.names("dest/f") == ["old.txt"], "cancelled replace: old folder restored")
        check(box.names("dest") == ["f"], "cancelled replace: no leftovers")
    }

    await test("replacing an item with itself") { box in
        let file = try box.file("dir/a", "only")
        for operation in [FileOperationProgress.Operation.copy, .move] {
            let result = run(operation, file, to: file, replacing: true)
            check(result.errors.count == 1, "itself: reported")
            check(box.read("dir/a") == "only" && box.names("dir") == ["a"], "itself: intact")
        }
    }

    await test("replacing a folder that contains the source") { box in
        try box.file("b/b/inner"); try box.file("b/other")
        let result = run(.move, box.url("b/b"), to: box.url("b"), replacing: true)
        check(result.errors.count == 1, "contains source: reported")
        check(box.names("b") == ["b", "other"], "contains source: intact")
    }

    await test("keep both destination") { box in
        let source = try box.file("src/a.txt", "new")
        try box.file("dest/a.txt", "old")
        let result = run(.copy, source, to: box.url("dest/a 2.txt"))
        check(result.allSucceeded, "keep both: succeeded")
        check(box.read("dest/a.txt") == "old" && box.read("dest/a 2.txt") == "new", "keep both: both present")
    }

    await test("create an empty file") { box in
        @MainActor func creates(_ path: String) -> Bool {
            (try? FileOperationService().createEmptyFile(at: box.url(path))) != nil
        }
        check(creates("new.txt") && box.read("new.txt") == "", "create: empty file")

        try box.file("taken.txt", "keep")
        check(!creates("taken.txt"), "create over a file: refused")
        check(box.read("taken.txt") == "keep", "create over a file: untouched")

        try box.file("folder/a", "keep")
        check(!creates("folder"), "create over a folder: refused")
        check(box.read("folder/a") == "keep", "create over a folder: untouched")

        try FileManager.default.createSymbolicLink(at: box.url("broken"), withDestinationURL: box.url("target"))
        check(!creates("broken"), "create over a broken link: refused")
        check(!FileManager.default.fileExists(atPath: box.url("target").path), "create over a broken link: target not made")
    }

    await test("move to another volume") { box in
        try await withVolume(box) {
            let source = try box.file("src/a", "new")
            try box.file("volume/a", "old")
            let moved = run(.move, source, to: box.url("volume/a"), replacing: true)
            check(moved.allSucceeded, "volume move: succeeded")
            check(box.read("volume/a") == "new" && box.names("src").isEmpty, "volume move: moved")

            let stuck = try box.file("locked/b", "keep")
            try box.file("volume/b", "old")
            try box.chmod("locked", 0o555)
            defer { try? box.chmod("locked", 0o755) }
            let failed = run(.move, stuck, to: box.url("volume/b"), replacing: true)
            check(failed.errors.count == 1, "undeletable original: reported")
            check(box.read("volume/b") == "keep", "undeletable original: copy kept")
            check(box.read("locked/b") == "keep", "undeletable original: still there")
            check(!box.names("volume").contains { $0.contains(".betterfinder-") }, "undeletable original: no leftovers")
        }
    }

    await test("move to another volume while the folder changes") { box in
        try await withVolume(box) {
            for name in ["1", "2", "3", "sub/4", "sub/5", "z/6"] { try box.file("src/f/\(name)", "old") }
            let root = box.root
            let result = run(.move, box.url("src/f"), to: box.url("volume/f"), progress: {
                guard $0.currentItemName == "5" else { return }
                // By now everything but z has been copied.
                try? "edited".write(to: root.appending(path: "src/f/1"), atomically: true, encoding: .utf8)
                // Same size and written in place, so only the date tells.
                try? Data("new".utf8).write(to: root.appending(path: "src/f/2"))
                try? "added".write(to: root.appending(path: "src/f/sub/new"), atomically: true, encoding: .utf8)
                try? FileManager.default.removeItem(at: root.appending(path: "src/f/3"))
            })
            check(box.read("src/f/1") == "edited" && box.read("src/f/2") == "new", "changed during a move: edits kept")
            check(box.read("src/f/sub/new") == "added", "changed during a move: new file kept")
            check(box.names("src/f") == ["1", "2", "sub"] && box.names("src/f/sub") == ["new"], "changed during a move: the rest removed \(box.names("src/f"))")
            check(box.names("volume/f") == ["1", "2", "3", "sub", "z"], "changed during a move: everything copied")
            check(result.completedSources.isEmpty && result.errors.count == 1, "changed during a move: reported \(result.errors)")
            check(["“1”", "“2”", "“new”"].allSatisfy { result.errors.first?.contains($0) == true }, "changed during a move: named \(result.errors)")
        }
    }

    await test("move a folder to another volume") { box in
        try await withVolume(box) {
            try box.file("src/f/a/b/c", "deep"); try box.folder("src/f/empty")
            try FileManager.default.createSymbolicLink(at: box.url("src/f/link"), withDestinationURL: try box.file("outside/kept"))
            let result = run(.move, box.url("src/f"), to: box.url("volume/f"))
            check(result.allSucceeded && result.completedSources.count == 1, "volume folder move: succeeded \(result.errors)")
            check(box.names("src").isEmpty && box.read("volume/f/a/b/c") == "deep", "volume folder move: moved")
            check(box.names("volume/f") == ["a", "empty", "link"] && box.names("outside") == ["kept"], "volume folder move: link not followed")
        }
    }

    await test("move a folder that can't be removed to another volume") { box in
        try await withVolume(box) {
            for name in ["a/1", "locked/2", "z/3"] { try box.file("src/f/\(name)", "keep") }
            try box.chmod("src/f/locked", 0o555)
            defer { try? box.chmod("src/f/locked", 0o755) }
            let result = run(.move, box.url("src/f"), to: box.url("volume/f"))
            check(result.errors.count == 1 && result.completedSources.isEmpty, "undeletable folder: reported once \(result.errors)")
            check(box.read("src/f/locked/2") == "keep" && box.read("volume/f/locked/2") == "keep", "undeletable folder: on both disks")
            check(box.names("src/f") == ["locked"], "undeletable folder: the rest removed \(box.names("src/f"))")

            try box.file("src/g/1"); try box.file("src/g/locked/2")
            try box.chmod("src/g/locked", 0o555)
            defer { try? box.chmod("src/g/locked", 0o755) }
            let root = box.root
            let both = run(.move, box.url("src/g"), to: box.url("volume/g"), progress: {
                if $0.currentItemName == "2" { FileManager.default.createFile(atPath: root.appending(path: "src/g/new").path, contents: nil) }
            })
            check(both.errors.count == 2 && both.errors.last?.contains("“new”") == true, "undeletable folder: kept files reported too \(both.errors)")
        }
    }

    await test("copy a folder's own metadata") { box in
        let (outer, inner) = try makeFolderWithMetadata(box)
        let expected = (metadata(outer), metadata(inner))
        defer { for path in ["src/outer/inner", "dest/inner"] { try? box.chmod(path, 0o700) } }
        let result = run(.copy, outer, to: box.url("dest"))
        check(result.allSucceeded, "folder metadata: copied \(result.errors)")
        check(metadata(box.url("dest")) == expected.0, "folder metadata: outer \(metadata(box.url("dest"))) from \(expected.0)")
        check(metadata(box.url("dest/inner")) == expected.1, "folder metadata: inner \(metadata(box.url("dest/inner"))) from \(expected.1)")
        check(box.read("dest/inner/file") == "text", "folder metadata: contents of a folder that can't be written to")
    }

    await test("move a folder's own metadata to another volume") { box in
        try await withVolume(box) {
            let (outer, _) = try makeFolderWithMetadata(box)
            // Otherwise what's inside couldn't be deleted afterwards.
            try box.chmod("src/outer/inner", 0o700)
            let expected = (metadata(outer), metadata(box.url("src/outer/inner")))
            let result = run(.move, outer, to: box.url("volume/f"))
            check(result.allSucceeded && !outer.itemExists, "volume metadata: moved \(result.errors)")
            check(metadata(box.url("volume/f")) == expected.0 && metadata(box.url("volume/f/inner")) == expected.1,
                  "volume metadata: kept \(metadata(box.url("volume/f")))")
        }
    }

    await test("cancel a copy of a folder that can't be written to") { box in
        let (outer, _) = try makeFolderWithMetadata(box)
        defer { try? box.chmod("src/outer/inner", 0o700) }
        let started = Flag()
        _ = run(.copy, outer, to: box.url("dest/f"), isCancelled: { started.isSet },
                progress: { if $0.currentItemName == "file" { started.isSet = true } })
        check(box.names("dest").isEmpty, "read-only folder: cancelled copy removed \(box.names("dest"))")
    }
}
