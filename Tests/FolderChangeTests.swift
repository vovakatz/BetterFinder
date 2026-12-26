import AppKit

private func names(_ pane: FileListViewModel) -> [String] { pane.displayItems.map(\.fileItem.name).sorted() }

private func size(_ pane: FileListViewModel, _ name: String) -> Int64? {
    pane.displayItems.first { $0.fileItem.name == name }?.fileItem.fileSize
}

/// Changes to a folder that's open, made by something else.
func runFolderChangeTests() async {
    await test("changes made by other computers") { box in
        try box.file("a", "1"); try box.file("sub/b", "1"); try box.file("closed/c")
        let pane = FileListViewModel(startURL: box.root)
        // As for a network disk, where macOS doesn't report changes. It does
        // here, but only after 200 ms, so what's found right away is the check.
        pane.isOnNetwork = { _ in true }
        await pane.reload()
        pane.toggleExpanded(pane.displayItems.first { $0.fileItem.name == "sub" }!.fileItem)
        await waitUntil { names(pane).contains("b") }
        check(pane.isPolling, "network: folder is checked regularly")
        var found = await pane.refreshIfChanged()
        check(!found, "network: nothing to do without changes")

        try box.file("new")
        found = await pane.refreshIfChanged()
        check(found && names(pane) == ["a", "b", "closed", "new", "sub"], "network: new file \(names(pane))")
        try FileManager.default.removeItem(at: box.url("a"))
        found = await pane.refreshIfChanged()
        check(found && names(pane) == ["b", "closed", "new", "sub"], "network: deleted file \(names(pane))")
        try box.file("sub/also new"); try FileManager.default.removeItem(at: box.url("sub/b"))
        found = await pane.refreshIfChanged()
        check(found && names(pane) == ["also new", "closed", "new", "sub"], "network: files in an open folder \(names(pane))")
        try box.file("new", "longer")
        found = await pane.refreshIfChanged()
        check(found && size(pane, "new") == 6, "network: changed file \(size(pane, "new") ?? -1)")
        try box.file(".hidden")
        found = await pane.refreshIfChanged()
        check(!found, "network: hidden files don't count while they aren't shown")
        try? await Task.sleep(for: .milliseconds(300))
        found = await pane.refreshIfChanged()
        check(!found, "network: found once")

        pane.isOnNetwork = { _ in false }
        pane.navigate(to: box.url("closed"))
        await waitUntil { !pane.isLoading }
        check(!pane.isPolling, "network: local folders aren't checked")
    }

    await test("files changed by other apps") { box in
        @MainActor func waitLonger(_ condition: () -> Bool) async { for _ in 0..<3 where !condition() { await waitUntil(condition) } }
        /// Writes to the same file, which changes nothing about its folder.
        @MainActor func append(_ path: String) throws {
            let file = try FileHandle(forWritingTo: box.url(path))
            try file.seekToEnd(); try file.write(contentsOf: Data("more".utf8)); try file.close()
        }
        @MainActor func checkChanges(in folder: String, _ name: String) async throws {
            try box.file("\(folder)/a", "1"); try box.file("\(folder)/sub/b", "1"); try box.file("\(folder)/other/c")
            let pane = FileListViewModel(startURL: box.url(folder))
            await pane.reload()
            pane.toggleExpanded(pane.displayItems.first { $0.fileItem.name == "sub" }!.fileItem)
            await waitUntil { names(pane).contains("b") }
            check(!pane.isPolling, "\(name): isn't checked over and over")
            // Changes from just before can still be on their way.
            try? await Task.sleep(for: .milliseconds(700))

            try append("\(folder)/a")
            await waitLonger { size(pane, "a") == 5 }
            check(size(pane, "a") == 5, "\(name): new size of a changed file \(size(pane, "a") ?? -1)")
            try append("\(folder)/sub/b")
            await waitLonger { size(pane, "b") == 5 }
            check(size(pane, "b") == 5, "\(name): changed file in an open folder \(size(pane, "b") ?? -1)")

            @MainActor func date() -> Date? { pane.displayItems.first { $0.fileItem.name == "other" }?.fileItem.dateModified }
            let before = date()
            try box.file("\(folder)/other/new")
            await waitLonger { date() != before }
            check(date() != before, "\(name): new date of a folder that something was added to")
        }
        try await checkChanges(in: "folder", "changed file")
        try await withVolume(box, format: "ExFAT") { try await checkChanges(in: "volume", "changed file on ExFAT") }
    }

    await test("telling panels about changes") { box in
        try box.file("folder/a.txt"); try box.file("folder/sub/inside"); try box.file("elsewhere")
        let pane = FileListViewModel(startURL: box.url("folder"))
        await pane.reload()
        // What was made just now can still be reported.
        try await Task.sleep(for: .seconds(2))

        @MainActor func changes(_ change: () throws -> Void) async throws -> Bool {
            let before = pane.contentVersion
            try change()
            for _ in 0..<3 where pane.contentVersion == before { await waitUntil { pane.contentVersion != before } }
            return pane.contentVersion != before
        }
        check(try await changes { try box.file("folder/new.png") }, "panels: new file")
        check(try await changes { try box.file("folder/new.png", "other content") }, "panels: file changed in place")
        check(try await changes { try FileManager.default.removeItem(at: box.url("folder/new.png")) }, "panels: file gone")
        let red = FileTag(name: "Red", color: .red)
        let row = Set(pane.items.filter { $0.name == "a.txt" }.map(\.id))
        let before = pane.contentVersion
        await pane.toggleTagOnSelection(red, on: row)
        check(pane.contentVersion != before, "panels: tag")
        try await Task.sleep(for: .seconds(2))
        let settled = pane.contentVersion
        try box.file("elsewhere", "changed")
        try await Task.sleep(for: .seconds(2))
        check(pane.contentVersion == settled, "panels: quiet otherwise")
    }

    await test("listing pictures") { box in
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
        for name in ["b10.png", "b2.PNG", ".hidden.png", "folder.png/x"] { try png.write(to: box.file(name)) }
        try box.file("notes.txt"); try box.file("a.heic")
        let found = try await FileSystemService().loadContents(of: box.root, showHiddenFiles: false, sortedBy: SortCriteria(field: .name, ascending: true), onlyImages: true)
        check(found.map(\.name) == ["a.heic", "b2.PNG", "b10.png"], "pictures: only those, in order \(found.map(\.name))")
    }
}
