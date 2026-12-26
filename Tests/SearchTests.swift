import AppKit

private func wait(_ condition: () -> Bool) async {
    for _ in 0..<500 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// Each as "subfolder/name", in the order they're listed.
private func found(_ pane: FileListViewModel) -> [String] {
    pane.displayItems.map { ($0.location.map { $0 + "/" } ?? "") + $0.fileItem.name }
}

func runSearchTests() async {
    await test("matching names") { _ in
        func matches(_ pattern: String, _ name: String) -> Bool { NamePattern(pattern).matches(name) }
        check(matches("port", "Report.pdf") && matches(" REPORT ", "report") && !matches("reports", "report"), "pattern: part of a name")
        check(matches("*.pdf", "a.PDF") && !matches("*.pdf", "a.pdf.zip") && matches("a?c", "abc") && !matches("a?c", "abbc"), "pattern: wildcards")
        check(matches("a.c", "a.c") && !matches("a.c", "abc") && matches("(1)", "a (1).txt") && matches("[x]", "[x]") && matches("a\\b", "a\\b"), "pattern: other characters mean themselves")
        check(matches("café", "cafe\u{301}.txt") && matches("cafe\u{301}", "café.txt"), "pattern: accents, however they're stored")
        check(matches("icon", "Icon\r") && matches("*.txt", "a\nb.txt"), "pattern: names with a line break")
        check(matches("", "a") && matches("  ", "a") && NamePattern("  ").isBlank && !NamePattern("a").isBlank, "pattern: blank matches all")
    }

    /// A pane that searches subfolders.
    @MainActor func open(_ url: URL) async -> FileListViewModel {
        let pane = FileListViewModel(startURL: url)
        pane.searchesSubfolders = true
        await pane.reload()
        return pane
    }
    @MainActor func search(_ text: String, in pane: FileListViewModel) async {
        pane.searchFilter = text
        await wait { !pane.isSearching }
    }

    await test("searching subfolders") { box in
        for name in ["note.txt", "a/note 2.txt", "a/deep/er/my note", "a/other", "b/Note folder/x", ".hidden/note", "b/.note", "App.app/Contents/note"] { try box.file(name) }
        try FileManager.default.createSymbolicLink(at: box.url("link"), withDestinationURL: box.url("a"))
        let pane = await open(box.root)
        await search("note", in: pane)
        check(found(pane) == ["b/Note folder", "a/deep/er/my note", "a/note 2.txt", "note.txt"], "subfolders: found \(found(pane))")
        check(pane.displayItems.allSatisfy { $0.depth == 0 } && pane.displayItems.first { $0.fileItem.name == "note.txt" }?.location == nil, "subfolders: flat, no location for this folder's own")
        check(pane.items.count == 5, "subfolders: the folder itself is still known")

        await search("note*", in: pane)
        check(found(pane) == ["b/Note folder", "a/note 2.txt", "note.txt"], "subfolders: new pattern \(found(pane))")
        pane.toggleSort(by: .name)
        await wait { found(pane).last == "a/note 2.txt" }
        check(found(pane) == ["b/Note folder", "note.txt", "a/note 2.txt"], "subfolders: sorted the other way \(found(pane))")
        pane.toggleSort(by: .name)
        pane.toggleHiddenFiles()
        await wait { found(pane).count == 4 }
        check(Set(found(pane)) == ["b/Note folder", "note.txt", "a/note 2.txt", ".hidden/note"], "subfolders: hidden folders too \(found(pane))")
        pane.toggleHiddenFiles()

        pane.searchesSubfolders = false
        check(found(pane) == ["note.txt"], "this folder: only what's in it \(found(pane))")
        pane.searchesSubfolders = true
        await wait { !pane.isSearching }
        check(found(pane).count == 3, "subfolders: again \(found(pane))")
        await search("", in: pane)
        check(found(pane).count == 5, "search cleared: the folder \(found(pane))")
        check(FileListViewModel(startURL: box.root).searchesSubfolders, "subfolders: remembered")

        await search("nothing like it", in: pane)
        check(found(pane) == [] && !pane.isSearching, "subfolders: nothing found")
        await search("note", in: pane)
        pane.navigate(to: box.url("b"))
        check(!pane.isSearching && pane.searchFilter.isEmpty, "subfolders: gone after opening a folder")
        await wait { !pane.isLoading }
        check(found(pane) == ["Note folder"], "subfolders: shows the opened folder \(found(pane))")
    }

    await test("search results that change") { box in
        for name in ["a/note 1", "a/b/note 2", "c/note 3"] { try box.file(name) }
        let pane = await open(box.root)
        pane.fileOperationQueue = FileOperationQueue()
        await search("note", in: pane)
        try box.file("c/new/note 4")
        await wait { found(pane).count == 4 }
        check(found(pane) == ["a/note 1", "a/b/note 2", "c/note 3", "c/new/note 4"], "results: added by another program \(found(pane))")
        try FileManager.default.removeItem(at: box.url("a/b"))
        await wait { found(pane).count == 3 }
        check(found(pane) == ["a/note 1", "c/note 3", "c/new/note 4"], "results: folder removed \(found(pane))")

        guard let first = pane.displayItems.first?.fileItem.url else { return check(false, "results: some left") }
        pane.selectedItems = [first]
        pane.renameItem(at: first, to: "note 9")
        await wait { found(pane).contains("a/note 9") && !pane.selectedItems.isEmpty }
        check(found(pane) == ["c/note 3", "c/new/note 4", "a/note 9"], "results: renamed \(found(pane))")
        check(pane.selectedItems.map(\.lastPathComponent) == ["note 9"], "results: renamed item selected")
        pane.renameItem(at: box.url("a/note 9"), to: "else")
        await wait { found(pane).count == 2 }
        check(found(pane) == ["c/note 3", "c/new/note 4"], "results: renamed to something else \(found(pane))")
    }

    await test("showing a result in its folder") { box in
        for name in ["a/b/note", "a/b/other"] { try box.file(name) }
        let pane = await open(box.root)
        await search("note", in: pane)
        guard let result = pane.displayItems.first?.fileItem.url else { return check(false, "show in folder: found") }
        pane.showInFolder(result)
        await wait { !pane.selectedItems.isEmpty }
        check(pane.currentURL.lastPathComponent == "b" && found(pane) == ["note", "other"], "show in folder: opened \(found(pane))")
        check(pane.selectedItems.map(\.lastPathComponent) == ["note"], "show in folder: selected")
    }

    await test("searching where it can't go") { box in
        for name in ["open/note", "closed/note"] { try box.file(name) }
        try box.chmod("closed", 0)
        defer { try? box.chmod("closed", 0o755) }
        let pane = await open(box.root)
        await search("note", in: pane)
        check(found(pane) == ["open/note"] && pane.errorMessage == nil, "search: unreadable folder skipped \(found(pane))")
        // No file has this tag.
        pane.openTagQuery(FileTag(name: "bf-tests-\(UUID().uuidString)", color: .none))
        pane.searchFilter = "note"
        check(!pane.isSearching && !pane.canSearchSubfolders, "search: not from a tag view")
        check(!FileListViewModel(startURL: URL(string: "network://")!).canSearchSubfolders, "search: not from the Network list")
    }

    await test("searching a big folder") { box in
        for i in 0..<200 {
            let folder = try box.folder("f\(i)/sub")
            for j in 0..<100 { FileManager.default.createFile(atPath: folder.appendingPathComponent("note \(j)").path, contents: nil) }
        }
        try box.file("note near")
        let pane = await open(box.root)
        let start = Date.now
        pane.searchFilter = "note 7"
        await wait { !pane.isSearching }
        let seconds = Date.now.timeIntervalSince(start)
        check(pane.displayItems.count == 200 * 11 && seconds < 3, "big folder: \(pane.displayItems.count) found in \(seconds) s")
        check(!pane.foundTooMany, "big folder: all of them")

        let few = FolderSearch(folder: box.root, pattern: NamePattern("note"), includesHidden: false, order: .default, limit: 50)
        var last: FolderSearch.Update?
        for await update in few.updates() { last = update }
        check(last?.files.count == 50 && last?.foundTooMany == true && last?.isComplete == true, "limit: stops \(last?.files.count ?? -1)")
        check(last?.files.contains { $0.name == "note near" } == true, "limit: nearest first")
        await search("note", in: pane)
        check(pane.foundTooMany && pane.displayItems.count == FolderSearch.defaultLimit, "limit: pane says so \(pane.displayItems.count)")
    }
}
