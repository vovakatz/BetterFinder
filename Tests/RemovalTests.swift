import Foundation

private final class Counter: @unchecked Sendable {
    nonisolated(unsafe) var value = 0
    nonisolated init() {}
}

private func fill(_ folder: URL, _ count: Int) {
    for i in 0..<count { FileManager.default.createFile(atPath: folder.appendingPathComponent("f\(i)").path, contents: nil) }
}

private func unlockAll(_ folder: URL) {
    lchflags(folder.path, 0)
    for case let url as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)! { lchflags(url.path, 0) }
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

    // Removes the items as the app does. Says yes or no to the question about
    // locked items, and never becomes an administrator.
    func remove(_ urls: [URL], _ operation: FileOperationProgress.Operation = .delete, unlock: Bool = true) async -> (questions: [String], removed: Int) {
        var questions: [String] = [], removed = 0, finished = 0
        ConflictPrompt.answer = { alert in
            questions.append(([alert.messageText, alert.informativeText].filter { !$0.isEmpty } + alert.buttons.map { "[\($0.title)]" }).joined(separator: " "))
            return alert.messageText.contains("permission") || !unlock ? .alertSecondButtonReturn : .alertFirstButtonReturn
        }
        defer { ConflictPrompt.answer = nil }
        let queue = FileOperationQueue()
        ItemDeleter.remove(urls, operation: operation, queue: queue, window: { nil }) { removed += $0.count; finished += 1 }
        await waitUntil("removal") { finished > 0 }
        // A second pass, for the locked ones.
        for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(10)); if finished > 1 { break } }
        await waitUntil("removal") { queue.current == nil }
        try? await Task.sleep(for: .milliseconds(30))
        return (questions, removed)
    }

    await test("delete locked items") { box in
        @MainActor func lock(_ path: String) { lchflags(box.url(path).path, UInt32(UF_IMMUTABLE)) }
        @MainActor func isLocked(_ path: String) -> Bool { var info = stat(); return lstat(box.url(path).path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0 }
        // Or the sandbox can't be deleted.
        defer { unlockAll(box.root) }

        try box.file("a"); lock("a")
        let kept = await remove([box.url("a")], unlock: false)
        check(kept.questions == ["“a” is locked. Do you want to delete it anyway? [Delete] [Cancel]"], "locked: a simple question \(kept.questions)")
        check(kept.removed == 0 && isLocked("a"), "locked: Cancel keeps it, and its lock")
        let file = await remove([box.url("a")])
        check(file.questions.count == 1 && file.removed == 1 && box.names("") == [], "locked: deleted after asking \(file)")

        try box.file("b"); try box.file("c"); try box.file("d"); lock("b"); lock("d")
        let several = await remove([box.url("b"), box.url("c"), box.url("d")])
        check(several.questions == ["2 of the items are locked. Do you want to delete them anyway? [Delete] [Cancel]"], "locked: one question for several \(several.questions)")
        check(several.removed == 3 && box.names("") == [], "locked: all deleted")

        try box.file("f/deep/locked"); try box.file("f/deep/other"); try box.file("f/sub/x"); lock("f/deep/locked"); lock("f/sub")
        let folder = await remove([box.url("f")])
        check(folder.questions == ["“f” contains locked items. Do you want to delete it anyway? [Delete] [Cancel]"], "locked: folder with locked items \(folder.questions)")
        check(folder.removed == 1 && box.names("") == [], "locked: folder deleted \(box.names(""))")

        try box.file("target"); lock("target")
        try FileManager.default.createSymbolicLink(at: box.url("link"), withDestinationURL: box.url("target"))
        lock("link")
        let link = await remove([box.url("link")])
        check(link.removed == 1 && box.names("") == ["target"] && isLocked("target"), "locked: a link, not what it leads to \(link)")

        // Locked, and in a folder that takes an administrator.
        try box.file("closed/e"); lock("closed/e"); try box.chmod("closed", 0o555)
        let closed = await remove([box.url("closed/e")])
        try box.chmod("closed", 0o755)
        check(closed.questions.count == 2 && closed.questions.last?.contains("permission") == true, "locked: administrator if that isn't enough \(closed.questions)")
        check(closed.removed == 0 && isLocked("closed/e"), "locked: locked again if it couldn't be deleted")
        try box.chmod("closed", 0o555)
        lchflags(box.url("closed/e").path, 0)
        let unlocked = await remove([box.url("closed/e")])
        try box.chmod("closed", 0o755)
        check(unlocked.questions.count == 1 && unlocked.questions[0].contains("permission"), "not locked: only the administrator question \(unlocked.questions)")
    }

    await test("move locked items to the Trash") { box in
        try await withVolume(box, size: "10m") {
            try box.file("volume/a", "text"); try box.file("volume/f/inside")
            for path in ["volume/a", "volume/f/inside", "volume/f"] { lchflags(box.url(path).path, UInt32(UF_IMMUTABLE)) }
            let result = await remove([box.url("volume/a"), box.url("volume/f")], .trash)
            let trash = "volume/.Trashes/\(getuid())"
            check(result.questions == ["2 of the items are locked. Do you want to move them to the Trash anyway? [Move to Trash] [Cancel]"], "locked trash: a simple question \(result.questions)")
            check(result.removed == 2 && box.read(trash + "/a") == "text" && box.names(trash + "/f") == ["inside"], "locked trash: moved \(result)")
        }
    }

    await test("administrator commands") { box in
        // The owner can run them too, so no password is needed to try them.
        try box.file("it's"); lchflags(box.url("it's").path, UInt32(UF_IMMUTABLE)); try box.folder("trash")
        let move = await ProcessRunner.run("/bin/sh", arguments: ["-c", ItemDeleter.administratorCommand(for: box.url("it's"), movingTo: box.url("trash/it's"))])
        check(move.exitCode == 0 && box.names("trash") == ["it's"] && box.names("") == ["trash"], "administrator: moves a locked file \(move.stderr)")
        let delete = await ProcessRunner.run("/bin/sh", arguments: ["-c", ItemDeleter.administratorCommand(for: box.url("trash/it's"), movingTo: nil)])
        check(delete.exitCode == 0 && box.names("trash") == [], "administrator: deletes \(delete.stderr)")
    }
}
