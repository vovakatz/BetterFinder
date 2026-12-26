import AppKit

private func wait(_ condition: () -> Bool) async {
    for _ in 0..<500 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

func runUndoTests() async {
    /// A pane with what its window would give it. Alerts are only noted down.
    @MainActor final class Window {
        let undo = UndoManager(), queue = FileOperationQueue()
        let pane: FileListViewModel
        var alerts: [String] = []

        init(_ folder: URL) async {
            pane = FileListViewModel(startURL: folder)
            pane.undoManager = undo
            pane.fileOperationQueue = queue
            ConflictPrompt.answer = { [weak self] in
                self?.alerts.append($0.messageText + " " + $0.informativeText)
                // For a name conflict, this is Replace. For locked items, Move to Trash.
                return .alertFirstButtonReturn
            }
            await pane.reload()
        }

        func settle() async {
            // What's asked for in one event is undone as one.
            try? await Task.sleep(for: .milliseconds(30))
            await wait { self.queue.current == nil && self.queue.pending.isEmpty }
            try? await Task.sleep(for: .milliseconds(30))
        }

        func undoNow() async { if undo.canUndo { undo.undo() }; await settle() }
        func redoNow() async { if undo.canRedo { undo.redo() }; await settle() }

        func move(_ urls: [URL], to folder: URL) async {
            pane.requestMoveItems(urls, destination: folder)
            if pane.showMoveConfirmation { pane.showMoveConfirmation = false; pane.confirmMoveItems() }
            await settle()
        }
    }
    defer { ConflictPrompt.answer = nil }

    await test("undo a rename") { box in
        try box.file("a", "text"); try box.file("folder/inside")
        let window = await Window(box.root)
        window.pane.renameItem(at: box.url("a"), to: "b")
        await window.settle()
        check(window.undo.undoActionName == "Rename" && box.names("") == ["b", "folder"], "undo rename: offered")
        await window.undoNow()
        check(box.read("a") == "text" && box.names("") == ["a", "folder"], "undo rename: old name \(box.names(""))")
        check(!window.undo.canUndo && window.undo.redoActionName == "Rename", "undo rename: can redo")
        await window.redoNow()
        check(box.read("b") == "text" && box.names("") == ["b", "folder"] && window.undo.canUndo, "redo rename: new name \(box.names(""))")

        window.pane.renameItem(at: box.url("b"), to: "B")
        await window.settle()
        await window.undoNow()
        check(box.names("") == ["b", "folder"], "undo rename: only the case \(box.names(""))")
        await window.redoNow()
        check(box.names("") == ["B", "folder"], "redo rename: only the case \(box.names(""))")

        window.pane.renameItem(at: box.url("B"), to: "a/b")
        await window.settle()
        check(window.alerts.count == 1, "failed rename: reported")
        await window.undoNow()
        check(box.names("") == ["b", "folder"], "failed rename: undo goes to the one before \(box.names(""))")
        check(window.alerts.count == 1, "undo rename: no errors \(window.alerts)")
    }

    await test("undo a move") { box in
        try box.file("from/a", "A"); try box.file("from/folder/inside", "I"); try box.file("to/other")
        let window = await Window(box.url("from"))
        await window.move([box.url("from/a"), box.url("from/folder")], to: box.url("to"))
        check(box.names("from") == [] && box.names("to") == ["a", "folder", "other"] && window.undo.undoActionName == "Move", "undo move: moved first")
        await window.undoNow()
        check(box.names("to") == ["other"] && box.read("from/a") == "A" && box.read("from/folder/inside") == "I", "undo move: all back \(box.names("from"))")
        await window.redoNow()
        check(box.names("from") == [] && box.names("to") == ["a", "folder", "other"], "redo move \(box.names("to"))")
        await window.undoNow()
        check(box.names("from") == ["a", "folder"] && window.alerts.isEmpty, "undo move: again \(window.alerts)")
    }

    await test("undo a move that replaced something") { box in
        try box.file("from/a", "new"); try box.file("to/a", "old")
        let window = await Window(box.url("from"))
        await window.move([box.url("from/a")], to: box.url("to"))
        check(box.read("to/a") == "new", "undo replace: replaced first")
        await window.undoNow()
        check(box.read("from/a") == "new" && box.names("to") == [], "undo replace: moved back")
    }

    await test("undo when something is in the way") { box in
        try box.file("from/a", "mine"); try box.file("from/b", "B"); try box.folder("to")
        let window = await Window(box.url("from"))
        await window.move([box.url("from/a"), box.url("from/b")], to: box.url("to"))
        try box.file("from/a", "newer")
        await window.undoNow()
        check(box.read("from/a") == "newer" && box.read("to/a") == "mine", "undo, name taken: nothing overwritten")
        check(box.read("from/b") == "B" && window.alerts.count == 1, "undo, name taken: the rest moved back, reported \(window.alerts)")
        await window.redoNow()
        check(box.names("from") == ["a"] && box.names("to") == ["a", "b"] && window.alerts.count == 1, "redo: only what was undone \(window.alerts)")
    }

    await test("undo when the item is gone") { box in
        try box.file("from/a", "mine"); try box.folder("to")
        let window = await Window(box.url("from"))
        await window.move([box.url("from/a")], to: box.url("to"))
        try FileManager.default.removeItem(at: box.url("to/a"))
        try box.file("to/a", "someone else’s")
        await window.undoNow()
        check(box.names("from") == [] && box.read("to/a") == "someone else’s", "undo, item gone: other file left alone")
        check(window.alerts.count == 1 && window.alerts[0].contains("“a” isn’t in “to” anymore."), "undo, item gone: reported \(window.alerts)")
        check(!window.undo.canUndo && !window.undo.canRedo, "undo, item gone: nothing left to redo")
    }

    await test("undo several actions") { box in
        try box.file("from/a", "A"); try box.folder("to")
        let window = await Window(box.url("from"))
        window.pane.renameItem(at: box.url("from/a"), to: "b")
        await window.settle()
        await window.move([box.url("from/b")], to: box.url("to"))
        // Without waiting for the first.
        window.undo.undo(); window.undo.undo()
        await window.settle()
        check(box.names("from") == ["a"] && box.names("to") == [] && window.alerts.isEmpty, "undo twice: in order \(window.alerts)")
        window.undo.redo(); window.undo.redo()
        await window.settle()
        check(box.names("from") == [] && box.names("to") == ["b"] && window.alerts.isEmpty, "redo twice: in order \(window.alerts)")
        window.undo.undo(); window.undo.redo(); window.undo.undo()
        await window.settle()
        check(box.names("from") == ["b"] && box.names("to") == [] && window.alerts.isEmpty, "undo, redo, undo at once \(window.alerts)")
    }

    await test("undo before it's done") { box in
        try box.file("from/a", "A"); try box.folder("to")
        let big = try box.folder("big")
        for i in 0..<5000 { FileManager.default.createFile(atPath: big.appendingPathComponent("\(i)").path, contents: nil) }
        let window = await Window(box.url("from"))
        window.pane.renameItem(at: box.url("from/a"), to: "b")
        await window.settle()
        // Keeps the queue busy, so that the move has to wait.
        window.queue.enqueueRemoval(of: [box.url("big")], operation: .delete) { _ in }
        window.pane.requestMoveItems([box.url("from/b")], destination: box.url("to"))
        if window.pane.showMoveConfirmation { window.pane.confirmMoveItems() }
        await wait { !window.queue.pending.isEmpty }
        check(!window.queue.pending.isEmpty, "undo while waiting: it had to wait")
        check(window.undo.undoActionName == "Move", "undo while waiting: it's the move \(window.undo.undoActionName)")
        window.undo.undo()
        await window.settle()
        check(box.names("from") == ["b"] && box.names("to") == [], "undo while waiting: never moved")
        check(!window.undo.canRedo && window.undo.undoActionName == "Rename", "undo while waiting: forgotten")
    }

    await test("undo after nothing happened") { box in
        try box.file("locked/a"); try box.folder("to")
        try box.chmod("locked", 0o555)
        defer { try? box.chmod("locked", 0o755) }
        let window = await Window(box.url("locked"))
        await window.move([box.url("locked/a")], to: box.url("to"))
        check(window.alerts.count == 1 && !window.undo.canUndo, "failed move: nothing to undo \(window.alerts)")
    }

    // On their own disk, so nothing ends up in the real Trash.
    await test("undo Move to Trash") { box in
        try await withVolume(box) {
            try box.file("volume/a", "A"); try box.file("volume/sub/a", "sub A"); try box.file("volume/locked", "L")
            lchflags(box.url("volume/locked").path, UInt32(UF_IMMUTABLE))
            let trash = "volume/.Trashes/\(getuid())"
            let window = await Window(box.url("volume"))
            @MainActor func trashed() -> Int { box.names(trash).filter { !$0.hasPrefix(".") }.count }

            window.pane.moveToTrash([box.url("volume/a"), box.url("volume/sub/a"), box.url("volume/locked")])
            await wait { trashed() == 3 }
            await window.settle()
            check(trashed() == 3 && window.undo.undoActionName == "Move to Trash", "undo trash: in the Trash \(box.names(trash))")
            await window.undoNow()
            check(box.read("volume/a") == "A" && box.read("volume/sub/a") == "sub A" && box.read("volume/locked") == "L", "undo trash: all back, in one step \(window.alerts)")
            check(trashed() == 0 && !window.undo.canUndo, "undo trash: nothing left there")
            await window.redoNow()
            check(trashed() == 3 && box.read("volume/a") == nil, "redo trash \(box.names(trash))")
            try box.file("volume/.Trashes/\(getuid())/filler")
            await window.undoNow()
            check(box.read("volume/a") == "A" && box.read("volume/sub/a") == "sub A", "undo trash: again")

            window.pane.moveToTrash([box.url("volume/a")])
            await wait { trashed() == 2 }
            await window.settle()
            for name in box.names(trash) where !name.hasPrefix(".") { try FileManager.default.removeItem(at: box.url(trash + "/" + name)) }
            let before = window.alerts.count
            await window.undoNow()
            check(window.alerts.count == before + 1 && box.read("volume/a") == nil, "undo trash: emptied since \(window.alerts.last ?? "")")
        }
    }

    await test("undo a move to another disk") { box in
        try await withVolume(box) {
            try box.file("from/folder/inside", "I")
            let window = await Window(box.url("from"))
            await window.move([box.url("from/folder")], to: box.url("volume"))
            check(box.read("volume/folder/inside") == "I" && box.names("from") == [], "undo, other disk: moved first")
            await window.undoNow()
            check(box.read("from/folder/inside") == "I" && !box.names("volume").contains("folder"), "undo, other disk: back")
            await window.redoNow()
            check(box.read("volume/folder/inside") == "I" && box.names("from") == [] && window.alerts.isEmpty, "redo, other disk \(window.alerts)")
        }
    }

    await test("undo renaming an open folder") { box in
        try box.file("one/inside")
        let window = await Window(box.root)
        window.pane.toggleExpanded(window.pane.items[0])
        await wait { window.pane.displayItems.count == 2 }
        window.pane.renameItem(at: window.pane.items[0].url, to: "two")
        await wait { window.pane.displayItems.map(\.fileItem.name) == ["two", "inside"] }
        await window.settle()
        await window.undoNow()
        await wait { window.pane.displayItems.map(\.fileItem.name) == ["one", "inside"] }
        check(window.pane.displayItems.map(\.fileItem.name) == ["one", "inside"], "undo rename: folder stays open \(window.pane.displayItems.map(\.fileItem.name))")
    }
}
