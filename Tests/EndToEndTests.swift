import Foundation

private func plan(_ sources: [URL], _ destination: URL, _ choice: ConflictChoice) async -> [TransferItem] {
    await TransferPlanner.plan(sources: sources, destination: destination, operation: .move) { _ in
        ConflictAnswer(choice: choice, applyToAll: true)
    } ?? []
}

private func move(_ items: [TransferItem]) -> FileOperationResult {
    FileOperationService().execute(items: items, operation: .move) { _ in }
}

/// Planning and running together, including changes on disk between the two.
func runEndToEndTests() async {
    await test("two queued replaces of one name") { box in
        try box.file("dest/R", "old")
        let first = await plan([try box.file("a/R", "from a")], box.url("dest"), .replace)
        let second = await plan([try box.file("b/R", "from b")], box.url("dest"), .replace)
        check(move(first).allSucceeded, "queued replace: first succeeds")
        check(move(second).errors.count == 1, "queued replace: second reported")
        check(box.read("dest/R") == "from a" && box.read("b/R") == "from b", "queued replace: nothing lost")
    }

    await test("file becomes a folder while queued") { box in
        try box.file("dest/x", "old")
        let items = await plan([try box.file("src/x", "new")], box.url("dest"), .replace)
        try FileManager.default.removeItem(at: box.url("dest/x"))
        try box.file("dest/x/inside", "keep")
        check(move(items).errors.count == 1, "changed item: reported")
        check(box.read("dest/x/inside") == "keep", "changed item: intact")
    }

    await test("existing folder holds another source, differing by case") { box in
        let inner = try box.file("dest/Foo/zbar.txt", "keep")
        let folder = try box.folder("a/foo")
        _ = move(await plan([folder, inner], box.url("dest"), .replace))
        check(box.read("dest/zbar.txt") == "keep" || box.read("dest/Foo/zbar.txt") == "keep", "case containment: source survives")
    }

    for (one, two) in [("straße", "strasse"), ("ﬁle", "file"), ("οδος", "οδοσ")] {
        await test("equal names \(one) and \(two)") { box in
            let sources = [try box.file("a/\(one)", "1"), try box.file("b/\(two)", "2")]
            try box.file("dest/\(one)", "old")
            _ = move(await plan(sources, box.url("dest"), .replace))
            let left = (box.names("dest").compactMap { box.read("dest/\($0)") })
                + [box.read("a/\(one)"), box.read("b/\(two)")].compactMap { $0 }
            check(left.contains("1") && left.contains("2"), "\(one)/\(two): both survive")
        }
    }

    await test("cancelled replace with a locked file in the copy") { box in
        let locked = try box.file("src/f/1"); try box.file("src/f/2")
        try box.file("dest/f/old.txt", "old")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        let items = await TransferPlanner.plan(sources: [box.url("src/f")], destination: box.url("dest"), operation: .copy) { _ in
            ConflictAnswer(choice: .replace, applyToAll: false)
        } ?? []
        // Cancels once the locked file has been copied.
        let partial = box.url("dest/f/1").path
        let result = FileOperationService().execute(
            items: items, operation: .copy,
            isCancelled: { FileManager.default.fileExists(atPath: partial) }, progress: { _ in })
        check(result.errors.isEmpty, "locked file: no error")
        check(box.names("dest/f") == ["old.txt"], "locked file: old folder restored")
        check(box.names("dest") == ["f"], "locked file: no leftovers")
        _ = try? FileManager.default.subpathsOfDirectory(atPath: box.url("dest").path).forEach {
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: box.url("dest/\($0)").path)
        }
    }

    await test("many conflicts") { box in
        let sources = try (0..<600).map { try box.file("src/\($0)") }
        for source in sources { try box.file("dest/\(source.lastPathComponent)") }
        let start = Date()
        let items = await plan(sources, box.url("dest"), .replace)
        let elapsed = Date().timeIntervalSince(start)
        check(items.count == 600, "many conflicts: all planned")
        check(elapsed < 4, "many conflicts: planned in \(elapsed) seconds")
    }
}
