import Foundation

private final class Counter: @unchecked Sendable {
    nonisolated(unsafe) var value = 0
    nonisolated init() {}
}

private func fill(_ folder: URL, _ count: Int) {
    for i in 0..<count { FileManager.default.createFile(atPath: folder.appendingPathComponent("f\(i)").path, contents: nil) }
}

private func waitUntil(_ name: String, _ condition: () -> Bool) async {
    for _ in 0..<1000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    check(false, "\(name): timed out")
}

func runRemovalTests() async {
    let service = FileOperationService()

    await test("delete") { box in
        try box.file("keep/inside"); try box.file("gone/deep/inside")
        try FileManager.default.createSymbolicLink(at: box.url("gone/link"), withDestinationURL: box.url("keep"))
        // Made once, since a folder's URL loses its trailing slash once it's gone.
        let gone = box.url("gone")
        let result = service.remove([gone, box.url("missing")], operation: .delete)
        check(result.completedSources == [gone], "delete: folder reported")
        check(box.names("") == ["keep"] && box.names("keep") == ["inside"], "delete: link not followed")
        check(result.errors.count == 1 && result.needsPermission.isEmpty, "delete: missing item is an error")
    }

    await test("delete without permission") { box in
        try box.file("locked/a"); try box.file("b"); try box.file("c")
        try box.chmod("locked", 0o555)
        defer { try? box.chmod("locked", 0o755) }
        let result = service.remove([box.url("b"), box.url("locked/a"), box.url("c")], operation: .delete)
        check(result.needsPermission == [box.url("locked/a")] && result.errors.isEmpty, "no permission: set apart")
        check(box.names("") == ["locked"], "no permission: the rest deleted")
    }

    await test("cancel a delete inside a folder") { box in
        fill(try box.folder("big"), 500)
        try box.file("next")
        let asked = Counter()
        let result = service.remove([box.url("big"), box.url("next")], operation: .delete, isCancelled: {
            asked.value += 1
            return asked.value > 100
        })
        let left = box.names("big").count
        check(left > 0 && left < 500, "cancel: stopped partway (\(left) left)")
        check(box.names("").contains("next"), "cancel: next item kept")
        check(result.completedSources.isEmpty && result.allSucceeded, "cancel: no errors")
    }

    await test("move to the Trash") { box in
        // On its own disk, so nothing ends up in the real Trash.
        let image = box.url("disk.dmg").path, mount = try box.folder("volume")
        try hdiutil(["create", "-quiet", "-size", "10m", "-fs", "APFS", "-volname", "bftests", image])
        try hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image])
        defer { try? hdiutil(["detach", "-quiet", "-force", mount.path]) }
        try box.file("volume/a", "trashed")
        let result = service.remove([box.url("volume/a")], operation: .trash)
        check(result.allSucceeded && result.completedSources.count == 1, "trash: done \(result.errors)")
        check(box.read("volume/a") == nil, "trash: gone from the folder")
        check(box.read("volume/.Trashes/\(getuid())/a") == "trashed", "trash: in the Trash, not deleted")
    }

    await test("delete from a pane") { box in
        fill(try box.folder("a/big"), 3000)
        try box.file("a/keep"); try box.file("b/in-b")
        let pane = FileListViewModel(startURL: box.url("a"))
        let queue = FileOperationQueue()
        pane.fileOperationQueue = queue
        await pane.reload()
        pane.selectedItems = [box.url("a/big"), box.url("a/keep")]
        pane.requestDelete([box.url("a/big")])

        let start = Date.now
        pane.confirmDelete()
        check(Date.now.timeIntervalSince(start) < 0.05 && box.url("a/big").itemExists, "pane: delete runs in the background")
        check(pane.selectedItems == [box.url("a/keep")], "pane: only the deleted item deselected")
        await waitUntil("pane delete") { queue.current == nil && pane.displayItems.count == 1 }
        check(box.names("a") == ["keep"], "pane: deleted")
    }

    await test("a delete waits for an earlier copy") { box in
        fill(try box.folder("src"), 1000)
        try box.folder("dest")
        let queue = FileOperationQueue()
        var copied = 0, removed = false
        queue.enqueue(
            items: [TransferItem(source: box.url("src"), destination: box.url("dest/src"), replacing: nil)],
            destination: box.url("dest"), operation: .copy
        ) { _ in copied = box.names("dest/src").count }
        queue.enqueueRemoval(of: [box.url("src")], operation: .delete) { _ in removed = true }
        check(queue.pending.count == 1, "order: delete queued")
        await waitUntil("copy, then delete") { removed }
        check(copied == 1000 && !box.url("src").itemExists, "order: copy finished first")
    }

    await test("cancel a queued delete that's running") { box in
        fill(try box.folder("big"), 5000)
        let queue = FileOperationQueue()
        var result: FileOperationResult?
        queue.enqueueRemoval(of: [box.url("big")], operation: .delete) { result = $0 }
        await waitUntil("delete started") { box.names("big").count < 5000 }
        queue.cancelCurrent()
        await waitUntil("delete cancelled") { result != nil }
        check(!box.names("big").isEmpty, "queue cancel: stopped partway")
        check(result?.allSucceeded == true && queue.current == nil, "queue cancel: no errors, queue free")
    }

    await test("administrator command quoting") { box in
        let file = try box.file("it's \"odd\" \\ $HOME `x`.txt", "ok")
        let script = "do shell script " + ItemDeleter.appleScriptQuote("cat " + ItemDeleter.shellQuote(file.path))
        let result = await ProcessRunner.run("/usr/bin/osascript", arguments: ["-e", script])
        check(result.stdout == "ok\n", "quoting: right file \(result.stderr)")
    }
}
