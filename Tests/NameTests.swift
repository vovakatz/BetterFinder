import AppKit

/// Creating and renaming in a pane, mostly with names that can't be used.
func runNameTests() async {
    var alerts: [String] = []
    ConflictPrompt.answer = { alerts.append($0.messageText); return .alertFirstButtonReturn }
    defer { ConflictPrompt.answer = nil }

    /// Runs `action`, then waits until the pane settles.
    func alertsAfter(_ pane: FileListViewModel, _ action: () -> Void) async -> [String] {
        alerts = []
        action()
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(5)) }
        while pane.isLoading { try? await Task.sleep(for: .milliseconds(5)) }
        return alerts
    }

    func open(_ box: Sandbox) async -> FileListViewModel {
        let pane = FileListViewModel(startURL: box.root)
        await pane.reload()
        return pane
    }
    func names(_ pane: FileListViewModel) -> [String] { pane.displayItems.map(\.fileItem.name).sorted() }

    await test("creating in a pane") { box in
        try box.file("file", "keep"); try box.file("folder/inside", "keep")
        let pane = await open(box)

        for taken in ["file", "folder"] {
            let folder = await alertsAfter(pane) { pane.createFolder(name: taken) }
            check(folder == ["The folder couldn’t be created."], "new folder over \(taken): reported")
            let file = await alertsAfter(pane) { pane.createFile(name: taken) }
            check(file == ["The file couldn’t be created."], "new file over \(taken): reported")
        }
        check(box.read("file") == "keep" && box.read("folder/inside") == "keep", "name taken: contents untouched")
        check(names(pane) == ["file", "folder"] && pane.errorMessage == nil, "name taken: list still shown")

        let created = await alertsAfter(pane) { pane.createFolder(name: "new"); pane.createFile(name: "new.txt") }
        check(created.isEmpty && names(pane) == ["file", "folder", "new", "new.txt"], "new name: created and listed")
    }

    await test("renaming in a pane") { box in
        try box.file("a", "a"); try box.file("b", "b"); try box.file("folder/inside", "keep")
        let pane = await open(box)

        for taken in ["b", "folder"] {
            let result = await alertsAfter(pane) { pane.renameItem(at: box.url("a"), to: taken) }
            check(result == ["“a” couldn’t be renamed."], "rename to \(taken): reported")
        }
        check(box.read("a") == "a" && box.read("b") == "b" && box.names("folder") == ["inside"], "rename to taken: nothing changed")
        check(names(pane) == ["a", "b", "folder"] && pane.errorMessage == nil, "rename to taken: list still shown")

        let same = await alertsAfter(pane) { pane.renameItem(at: box.url("a"), to: "a") }
        check(same.isEmpty && box.read("a") == "a", "rename to itself: nothing happens")
        let letterCase = await alertsAfter(pane) { pane.renameItem(at: box.url("a"), to: "A") }
        check(letterCase.isEmpty && names(pane) == ["A", "b", "folder"], "rename letter case: done \(letterCase) \(names(pane))")
        let free = await alertsAfter(pane) { pane.renameItem(at: box.url("folder"), to: "moved") }
        check(free.isEmpty && box.read("moved/inside") == "keep" && names(pane) == ["A", "b", "moved"], "rename folder: done")
        let gone = await alertsAfter(pane) { pane.renameItem(at: box.url("gone"), to: "x") }
        check(gone.count == 1, "rename a missing file: reported")
    }

    await test("names that lead to another folder") { box in
        try box.file("in/a", "a"); try box.folder("in/sub")
        let pane = FileListViewModel(startURL: box.url("in"))
        await pane.reload()
        for name in ["sub/new", "../new", "/new", "..", "."] {
            let folder = await alertsAfter(pane) { pane.createFolder(name: name) }
            let file = await alertsAfter(pane) { pane.createFile(name: name) }
            let rename = await alertsAfter(pane) { pane.renameItem(at: box.url("in/a"), to: name) }
            check(folder.count == 1 && file.count == 1 && rename.count == 1, "name \(name): refused each time")
        }
        check(box.names("") == ["in"] && box.names("in") == ["a", "sub"] && box.names("in/sub").isEmpty, "bad names: nothing created or moved")
        let dots = await alertsAfter(pane) { pane.renameItem(at: box.url("in/a"), to: "..a.txt") }
        check(dots.isEmpty && box.names("in") == ["..a.txt", "sub"], "name starting with dots: allowed")
    }

    await test("blank names") { box in
        try box.file("a")
        let pane = await open(box)
        for name in ["", " ", "  \t", "\n", "\u{a0}"] {
            let folder = await alertsAfter(pane) { pane.createFolder(name: name) }
            let file = await alertsAfter(pane) { pane.createFile(name: name) }
            let rename = await alertsAfter(pane) { pane.renameItem(at: box.url("a"), to: name) }
            check(folder.count == 1 && file.count == 1 && rename.count == 1, "blank name \(name.debugDescription): refused each time \(folder) \(file) \(rename)")
        }
        check(box.names("") == ["a"], "blank names: nothing created \(box.names(""))")
        let spaces = await alertsAfter(pane) { pane.createFile(name: "a b") }
        check(spaces.isEmpty && box.names("") == ["a", "a b"], "name with a space in it: allowed")
    }

    await test("asking before deleting for good") { box in
        for name in ["a", "b", "c", "d", "e10", "e9"] { try box.file(name) }
        let pane = await open(box)
        @MainActor func prompt(_ names: [String]) -> String {
            pane.requestDelete(Set(names.map { box.url($0) }))
            return pane.deletePrompt.title + " " + pane.deletePrompt.message
        }
        check(prompt(["a"]) == "Delete “a” permanently? It will be deleted right away. You can’t undo this.", "delete prompt: one item \(prompt(["a"]))")
        let two = prompt(["b", "a"])
        check(two == "Delete 2 items permanently? “a” and “b” will be deleted right away. You can’t undo this.", "delete prompt: two items \(two)")
        let all = prompt(["e10", "e9", "a", "b", "c", "d"])
        check(all == "Delete 6 items permanently? “a”, “b”, “c” and 3 more will be deleted right away. You can’t undo this.", "delete prompt: many \(all)")
    }

    await test("counting items") { _ in
        check([0, 1, 2, 1500].map(\.itemCount) == ["0 items", "1 item", "2 items", "\(1500.formatted()) items"], "count: \([0, 1, 2, 1500].map(\.itemCount))")
    }
}
