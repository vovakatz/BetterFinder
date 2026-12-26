import AppKit

private func edit(_ url: URL) throws -> EditedFile {
    let date = EditedFile.modificationDate(of: url)
    return EditedFile(url: url, text: try String(contentsOf: url, encoding: .utf8), date: date)
}

func runEditedFileTests() async {
    await test("edited file") { box in
        let file = try edit(try box.file("a.txt", "one"))
        try box.file("b.txt", "other")
        check(!file.hasChanges && !file.isChangedOnDisk, "edit: starts clean")
        file.text = "two"
        check(file.hasChanges && box.read("a.txt") == "one", "edit: not saved yet")
        try file.save()
        check(box.read("a.txt") == "two" && box.read("b.txt") == "other", "edit: saved to its own file")
        check(!file.hasChanges && !file.isChangedOnDisk, "edit: own save isn't an outside change")
    }

    await test("edited file changed by another program") { box in
        let file = try edit(try box.file("a.txt", "one"))
        file.text = "mine"
        try await Task.sleep(for: .milliseconds(20))
        try box.file("a.txt", "theirs")
        check(file.isChangedOnDisk && file.hasChanges, "outside change: noticed, edits kept")
        file.acceptChangeOnDisk()
        check(!file.isChangedOnDisk && file.hasChanges, "outside change: asked about once")
        try FileManager.default.removeItem(at: box.url("a.txt"))
        check(!file.isChangedOnDisk, "deleted file: nothing to overwrite")
        try file.save()
        check(box.read("a.txt") == "mine", "deleted file: saving brings it back")
    }

    await test("edited file that can't be saved") { box in
        let file = try edit(try box.file("locked/a.txt", "one"))
        file.text = "two"
        try box.chmod("locked", 0o555)
        defer { try? box.chmod("locked", 0o755) }
        check((try? file.save()) == nil, "failed save: reported")
        check(file.hasChanges && file.text == "two" && box.read("locked/a.txt") == "one", "failed save: edits kept")
    }

    await test("what saving keeps") { box in
        let script = try box.file("run.sh", "old")
        check(setxattr(script.path, "com.apple.metadata:_kMDItemUserTags", "x", 1, 0, 0) == 0, "save: tagged")
        try FileManager.default.setAttributes([.posixPermissions: 0o755, .creationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: script.path)
        @MainActor func kept() -> String { metadata(script).replacing(#/modified \d+ /#, with: "") }
        let before = kept()
        let file = try edit(script)
        file.text = "new"
        try file.save()
        check(box.read("run.sh") == "new", "save: text written")
        check(kept() == before, "save: metadata kept \(kept()) from \(before)")
        check(box.names("") == ["run.sh"], "save: no leftovers \(box.names(""))")
        check(!file.isChangedOnDisk, "save: own save isn't an outside change")
    }

    await test("saving through a link") { box in
        let target = try box.file("repo/zshrc", "old")
        let link = box.url("home/.zshrc")
        try box.folder("home")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../repo/zshrc")
        let file = try edit(link)
        file.text = "mine"
        try file.save()
        check((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == "../repo/zshrc", "link: still a link")
        check(box.read("repo/zshrc") == "mine" && box.names("home") == [".zshrc"] && box.names("repo") == ["zshrc"], "link: its file has the text")
        check(!file.isChangedOnDisk, "link: own save isn't an outside change")

        try await Task.sleep(for: .milliseconds(20))
        try "theirs".write(to: target, atomically: false, encoding: .utf8)
        check(file.isChangedOnDisk, "link: change to its file noticed")

        try FileManager.default.removeItem(at: target)
        file.text = "back"
        try file.save()
        check(box.read("repo/zshrc") == "back" && (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil,
              "link: saving brings its file back")

        // ".." is relative to the real folder, not to the link that leads there.
        try box.file("repo/shared/app", "old"); try box.folder("repo/config")
        try FileManager.default.createSymbolicLink(atPath: box.url("repo/config/app").path, withDestinationPath: "../shared/app")
        try FileManager.default.createSymbolicLink(atPath: box.url("home/config").path, withDestinationPath: "../repo/config")
        let nested = try edit(box.url("home/config/app"))
        nested.text = "nested"
        try nested.save()
        check(box.read("repo/shared/app") == "nested" && box.names("home") == [".zshrc", "config"], "link: inside a linked folder")
    }
}

func runQuitTests() async {
    var asked: [String] = []
    var answers: [NSApplication.ModalResponse] = []
    ConflictPrompt.answer = { alert in
        asked.append(alert.messageText)
        return answers.isEmpty ? .alertThirdButtonReturn : answers.removeFirst()
    }
    defer { ConflictPrompt.answer = nil }

    await test("quitting with unsaved edits") { box in
        @MainActor func open(_ name: String) throws -> EditedFile {
            let url = try box.file(name, "old")
            let file = EditedFile(url: url, text: "old", date: EditedFile.modificationDate(of: url))
            EditPrompt.track(file, in: nil)
            return file
        }
        let a = try open("a"), b = try open("b"), c = try open("c")
        check(!EditPrompt.hasUnsavedEdits, "quit: nothing to ask about")
        let quits = await EditPrompt.saveBeforeQuitting()
        check(quits && asked.isEmpty, "quit: doesn't ask without edits")

        a.text = "new a"; b.text = "new b"
        answers = [.alertSecondButtonReturn, .alertThirdButtonReturn]
        let cancelled = await EditPrompt.saveBeforeQuitting()
        check(!cancelled && asked.count == 2, "quit: cancelled at the second file")
        check(a.hasChanges && b.hasChanges && box.read("a") == "old" && box.read("b") == "old", "quit: cancelling keeps all edits")

        answers = [.alertFirstButtonReturn, .alertSecondButtonReturn]
        let done = await EditPrompt.saveBeforeQuitting()
        check(done && box.read("a") == "new a" && box.read("b") == "old", "quit: saves only what was chosen")
        check(!EditPrompt.isAsking && c.text == "old", "quit: finished asking")
    }

    // MARK: Files still being copied

    @MainActor func startReplacing(_ box: Sandbox, in queue: FileOperationQueue) throws {
        let source = try box.folder("src/Big")
        for i in 0..<3000 { FileManager.default.createFile(atPath: source.appendingPathComponent("f\(i)").path, contents: Data("new".utf8)) }
        try box.file("dest/Big/old.txt", "old")
        queue.enqueue(
            items: [TransferItem(source: source, destination: box.url("dest/Big"), replacing: FileIdentity(of: box.url("dest/Big")))],
            destination: box.url("dest"), operation: .copy) { _ in }
    }
    @MainActor func waitForCopying(_ box: Sandbox) async {
        await waitUntil { let count = box.names("dest/Big").count; return count > 1 && count < 3000 }
    }

    await test("quitting during a copy") { box in
        asked = []; answers = []
        let queue = FileOperationQueue()
        check(!QuitPrompt.isNeeded, "quit during a copy: nothing to ask about when idle")
        try startReplacing(box, in: queue)
        await waitForCopying(box)
        check(QuitPrompt.isNeeded, "quit during a copy: needs to ask")

        answers = [.alertFirstButtonReturn]
        let quits = await QuitPrompt.prepareToQuit()
        check(!quits && asked.count == 1 && queue.current != nil, "quit during a copy: can keep going")

        answers = [.alertSecondButtonReturn]
        let stopped = await QuitPrompt.prepareToQuit()
        check(stopped && queue.current == nil, "quit during a copy: waits until it has stopped")
        check(box.names("dest/Big") == ["old.txt"] && box.names("dest") == ["Big"], "quit during a copy: old folder put back \(box.names("dest"))")
        check(!QuitPrompt.isNeeded, "quit during a copy: nothing left to ask about")
    }

    await test("quitting with operations waiting") { box in
        asked = []; answers = [.alertSecondButtonReturn]
        let queue = FileOperationQueue()
        try startReplacing(box, in: queue)
        queue.enqueueRemoval(of: [try box.file("keep")], operation: .delete) { _ in }
        let quits = await QuitPrompt.prepareToQuit()
        check(quits && queue.current == nil && queue.pending.isEmpty, "quit with a queue: all stopped")
        check(box.read("keep") == "x", "quit with a queue: waiting operation never ran")
    }

    await test("quitting after closing the window that was copying") { box in
        asked = []; answers = [.alertSecondButtonReturn]
        var queue: FileOperationQueue? = FileOperationQueue()
        try startReplacing(box, in: queue!)
        await waitForCopying(box)
        queue = nil
        check(QuitPrompt.isNeeded, "quit without a window: still asks")
        let quits = await QuitPrompt.prepareToQuit()
        check(quits && asked.count == 1, "quit without a window: asked")
        check(box.names("dest/Big") == ["old.txt"] && box.names("dest") == ["Big"], "quit without a window: old folder put back")
    }

    await test("quitting with a copy and unsaved edits") { box in
        asked = []; answers = [.alertSecondButtonReturn, .alertThirdButtonReturn]
        let url = try box.file("note", "old")
        let file = EditedFile(url: url, text: "old", date: EditedFile.modificationDate(of: url))
        EditPrompt.track(file, in: nil)
        file.text = "new"
        let queue = FileOperationQueue()
        try startReplacing(box, in: queue)
        await waitForCopying(box)
        let quits = await QuitPrompt.prepareToQuit()
        check(!quits && asked.count == 2, "quit with both: cancelled at the edits")
        check(queue.current != nil, "quit with both: copy not stopped")
        await waitUntil { queue.current == nil }
        check(box.names("dest/Big").count == 3000 && file.hasChanges, "quit with both: copy finished, edits kept")
        file.text = "old"
    }
}
