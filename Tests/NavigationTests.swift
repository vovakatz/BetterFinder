import AppKit

private func waitUntilLoaded(_ pane: FileListViewModel) async {
    for _ in 0..<500 {
        // Let a load that was only just requested start.
        try? await Task.sleep(for: .milliseconds(10))
        if !pane.isLoading { return }
    }
    check(false, "pane never finished loading")
}

private func names(_ pane: FileListViewModel) -> [String] { pane.displayItems.map(\.fileItem.name).sorted() }

private func open(_ url: URL) async -> FileListViewModel {
    let pane = FileListViewModel(startURL: url)
    await pane.reload()
    return pane
}

private func isShowingFolder(_ pane: FileListViewModel) -> Bool { pane.mode == .directory(pane.currentURL) }

func runNavigationTests() async {
    // No file has this tag, so the query finds nothing.
    let tag = FileTag(name: "bf-tests-\(UUID().uuidString)", color: .none)

    await test("leaving a folder while it loads") { box in
        for i in 0..<3000 { FileManager.default.createFile(atPath: try box.folder("big").appendingPathComponent("f\(i)").path, contents: nil) }
        try box.file("small/only")
        let pane = FileListViewModel(startURL: box.url("big"))
        async let slow: Void = pane.reload()
        try await Task.sleep(for: .milliseconds(5))
        check(pane.isLoading, "leave: still loading")
        pane.navigate(to: box.url("small"))
        await slow
        await waitUntilLoaded(pane)
        check(names(pane) == ["only"], "leave: shows the new folder")

        async let slowAgain: Void = pane.reload()
        pane.navigate(to: box.url("big"))
        try await Task.sleep(for: .milliseconds(5))
        pane.openTagQuery(tag)
        await slowAgain
        try await Task.sleep(for: .milliseconds(400))
        check(names(pane).isEmpty && pane.mode == .tagQuery(tag), "leave for a tag: folder not shown")
    }

    await test("back and forward") { box in
        try box.file("a/in-a"); try box.file("b/in-b")
        let pane = await open(box.url("a"))
        pane.navigate(to: box.url("b"))
        await waitUntilLoaded(pane)
        pane.selectedItems = [box.url("b/in-b")]
        pane.goBack()
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-a"] && isShowingFolder(pane), "back: shows and names the folder")
        check(pane.selectedItems.isEmpty, "back: selection cleared")
        pane.goForward()
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-b"] && isShowingFolder(pane), "forward: shows and names the folder")
    }

    await test("tag view") { box in
        try box.file("a/in-a"); try box.file("b/in-b")
        let pane = await open(box.url("a"))
        pane.navigate(to: box.url("b"))
        await waitUntilLoaded(pane)

        pane.openTagQuery(tag)
        // Let the query finish first, or its results could hide the bug.
        await waitUntilLoaded(pane)
        // They would go into a folder that isn't on screen.
        let pasteboard = NSPasteboard.withUniqueName(), queue = FileOperationQueue()
        defer { pasteboard.releaseGlobally() }
        pane.clipboardService = ClipboardService(pasteboard: pasteboard)
        pane.fileOperationQueue = queue
        let other = try box.file("other")
        pane.copyItems([other])
        check(!pane.isShowingFolder && !pane.canPaste, "tag view: nothing can be added")
        pane.createFolder(name: "new")
        pane.createFile(name: "new.txt")
        pane.pasteItems()
        pane.requestMoveItems([other])
        pane.requestCopyItems([other])
        await pane.zipItems([other])
        var sawFolder = false
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(10))
            if !names(pane).isEmpty || queue.current != nil { sawFolder = true }
        }
        check(!sawFolder && pane.mode == .tagQuery(tag), "tag view: stays as it is")
        check(!pane.showMoveConfirmation && !pane.showCopyConfirmation, "tag view: a drop asks nothing")
        check(box.names("b") == ["in-b"] && box.names("") == ["a", "b", "other"], "tag view: nothing was added \(box.names("b")) \(box.names(""))")
        // Into one of the folders that it shows.
        pane.requestCopyItems([other], destination: box.url("a"))
        if pane.showCopyConfirmation { pane.confirmCopyItems() }
        await waitUntil { box.names("a").count == 2 && queue.current == nil }
        check(box.names("a") == ["in-a", "other"], "tag view: dropping on a folder works \(box.names("a"))")
        try FileManager.default.removeItem(at: box.url("a/other"))

        check(pane.canGoBack, "tag view: can go back")
        pane.goBack()
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-b"] && isShowingFolder(pane), "tag view: back returns to the folder it was opened from")
        check(pane.isShowingFolder && pane.canPaste, "tag view: things can be added again")
        pane.goBack()
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-a"], "tag view: not added to the history")

        pane.openTagQuery(tag)
        pane.goForward()
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-b"] && isShowingFolder(pane), "tag view: forward leaves it")

        let single = await open(box.url("a"))
        single.openTagQuery(tag)
        check(single.canGoBack, "tag view: can go back with no history")
        single.closeTagQuery()
        await waitUntilLoaded(single)
        check(names(single) == ["in-a"] && !single.canGoBack, "tag view: closed")
    }

    await test("file changes show up after navigating") { box in
        try box.file("a/one"); try box.folder("b")
        let pane = await open(box.url("b"))
        pane.navigate(to: box.url("a"))
        await waitUntilLoaded(pane)
        pane.goBack()
        await waitUntilLoaded(pane)
        pane.goForward()
        await waitUntilLoaded(pane)
        try box.file("a/two")
        for _ in 0..<200 where names(pane) != ["one", "two"] { try await Task.sleep(for: .milliseconds(10)) }
        check(names(pane) == ["one", "two"], "monitoring: new file appears")
    }

    await test("expanding a folder, then leaving") { box in
        try box.file("a/sub/child"); try box.file("b/in-b")
        let pane = await open(box.url("a"))
        if let sub = pane.displayItems.first?.fileItem { pane.toggleExpanded(sub) }
        for _ in 0..<200 where pane.displayItems.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        check(names(pane) == ["child", "sub"], "expand: child listed")
        pane.navigate(to: box.url("b"))
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-b"] && pane.childItems.isEmpty, "expand: gone after leaving")
    }

    await test("selection after changing location") { box in
        try box.file("a/sub/child"); try box.file("a/file"); try box.file("b/in-b")
        let pane = await open(box.url("a"))
        @MainActor func selectAll() { pane.selectedItems = Set(pane.displayItems.map { $0.id }) }

        selectAll()
        check(pane.selectionCount == 2, "selection: counted")
        await pane.reload()
        check(pane.selectionCount == 2, "selection: kept when reloading")
        let moves: [(String, () -> Void)] = [
            ("navigate", { pane.navigate(to: box.url("b")) }), ("back", { pane.goBack() }), ("forward", { pane.goForward() }),
            ("open tag", { pane.openTagQuery(tag) }), ("close tag", { pane.closeTagQuery() })
        ]
        for (name, move) in moves {
            selectAll()
            move()
            check(pane.selectedItems.isEmpty && pane.selectionCount == 0, "selection: cleared by \(name)")
            await waitUntilLoaded(pane)
        }
    }

    await test("selection of items that disappear") { box in
        for name in ["folder/child", "keep", "gone", ".hidden"] { try box.file("a/\(name)") }
        let pane = FileListViewModel(startURL: box.url("a"))
        pane.showHiddenFiles = true
        await pane.reload()
        @MainActor func item(_ name: String) -> FileItem? { pane.displayItems.first { $0.fileItem.name == name }?.fileItem }
        @MainActor func select(_ names: String...) { pane.selectedItems = Set(names.compactMap { item($0)?.id }) }
        @MainActor func selected() -> [String] { pane.selectedItems.map(\.lastPathComponent).sorted() }

        pane.toggleExpanded(item("folder")!)
        for _ in 0..<200 where item("child") == nil { try await Task.sleep(for: .milliseconds(5)) }
        select("child", "keep")
        pane.toggleExpanded(item("folder")!)
        check(selected() == ["keep"] && pane.selectionCount == 1, "disappear: folder collapsed \(selected())")

        select("gone", "keep")
        pane.searchFilter = "kee"
        check(selected() == ["keep"], "disappear: searched")
        pane.searchFilter = ""
        check(selected() == ["keep"], "disappear: search cleared")

        select(".hidden", "keep")
        pane.showHiddenFiles = false
        await pane.reload()
        check(selected() == ["keep"], "disappear: hidden files off")

        select("gone", "keep")
        try FileManager.default.removeItem(at: box.url("a/gone"))
        for _ in 0..<200 where item("gone") != nil { try await Task.sleep(for: .milliseconds(10)) }
        check(selected() == ["keep"] && pane.selectionCount == 1, "disappear: deleted by another program")
    }

    await test("search text") { box in
        for name in ["a/one", "a/two", "b/three", "b/four"] { try box.file(name) }
        let left = await open(box.url("a")), right = await open(box.url("b"))
        @MainActor func search(_ text: String, in pane: FileListViewModel) async {
            pane.searchText = text
            for _ in 0..<100 where pane.searchFilter != text { try? await Task.sleep(for: .milliseconds(10)) }
        }
        await search("one", in: left)
        check(names(left) == ["one"] && names(right) == ["four", "three"], "search: only in its own pane")
        await search("thr", in: right)
        await search("", in: right)
        check(left.searchText == "one" && names(left) == ["one"], "search: clearing it in one pane leaves the other alone")
        check(names(right) == ["four", "three"], "search: cleared")

        left.searchText = "tw"
        left.navigate(to: box.url("b"))
        check(left.searchText.isEmpty && left.searchFilter.isEmpty, "search: gone after opening another folder")
        await waitUntilLoaded(left)
        try await Task.sleep(for: .milliseconds(300))
        check(names(left) == ["four", "three"], "search: a search that hadn't started doesn't follow \(names(left))")
    }

    await test("already showing a location") { box in
        try box.file("a/in-a"); try box.folder("b")
        try FileManager.default.createSymbolicLink(at: box.url("link"), withDestinationURL: box.url("a"))
        let pane = await open(box.url("a"))
        check(pane.isShowing(box.url("a")) && pane.isShowing(box.url("link")), "showing: the open folder")
        check(!pane.isShowing(box.url("b")), "showing: another folder")
        pane.openTagQuery(tag)
        check(!pane.isShowing(box.url("a")), "showing: not the folder under a tag view")
    }

    await test("sorting") { box in
        try box.file("list/b.txt", "1"); try box.file("list/a10.md", "333"); try box.file("list/a2.txt", "22"); try box.folder("list/zfolder")
        let pane = await open(box.url("list"))
        @MainActor func shown() -> [String] { pane.displayItems.map(\.fileItem.name) }
        check(shown() == ["zfolder", "a2.txt", "a10.md", "b.txt"], "sort: by name, folders first \(shown())")
        let found = Array(pane.displayItems.map(\.fileItem).reversed())

        pane.openTagQuery(tag)
        await waitUntilLoaded(pane)
        // Stands in for Spotlight, which reports results in any order.
        pane.tagQueryService.onUpdate?(found)
        check(shown() == ["zfolder", "a2.txt", "a10.md", "b.txt"], "sort: tag results arrive sorted \(shown())")
        @MainActor func click(_ field: SortField) async { pane.toggleSort(by: field); try? await Task.sleep(for: .milliseconds(30)) }
        await click(.size)
        check(shown() == ["zfolder", "b.txt", "a2.txt", "a10.md"], "sort: tag view by size \(shown())")
        await click(.size)
        check(shown() == ["zfolder", "a10.md", "a2.txt", "b.txt"], "sort: tag view by size, reversed \(shown())")
        pane.tagQueryService.onUpdate?(found)
        check(shown() == ["zfolder", "a10.md", "a2.txt", "b.txt"], "sort: kept when results update")
    }

    await test("history") { box in
        let a = box.url("a"), b = box.url("b"), c = box.url("c")
        var state = NavigationState(url: a)
        check(state.goBack() == nil && state.goForward() == nil && state.currentURL == a, "history: nowhere to go")
        state.navigate(to: a)
        check(!state.canGoBack, "history: same folder not added")
        state.navigate(to: b)
        state.navigate(to: c)
        check(state.goBack() == b && state.goBack() == a && !state.canGoBack, "history: back in order")
        check(state.goForward() == b && state.canGoForward, "history: forward in order")
        state.navigate(to: a)
        check(!state.canGoForward && state.goBack() == b, "history: a new place replaces forward")
    }

    await test("parents and paths") { _ in
        @MainActor func names(_ state: NavigationState) -> [String] { Array(state.pathComponents.map(\.name)) }
        check(NavigationState(url: URL(filePath: "/")).parentURL == nil, "path: / has no parent")
        let local = NavigationState(url: URL(filePath: "/usr/bin"))
        check(local.parentURL?.path == "/usr" && local.pathComponents.map(\.url.path) == ["/", "/usr", "/usr/bin"], "path: local folder")

        let network = NavigationState(url: URL(string: "network://")!)
        check(!network.canGoToParent && names(network) == ["Network"], "path: Network list")
        let server = NavigationState(url: URL(string: "network://nas.local")!)
        check(server.parentURL == URL(string: "network://") && names(server) == ["Network", "nas"], "path: server")

        var share = NavigationState(url: URL(filePath: "/Volumes/docs/one/two"))
        share.networkMounts[URL(filePath: "/Volumes/docs")] = (hostname: "nas.local", shareName: "Docs")
        check(names(share) == ["Network", "nas", "Docs", "one", "two"], "path: folder in a share \(names(share))")
        check(share.parentURL?.path == "/Volumes/docs/one", "path: parent in a share")
        share.navigate(to: URL(filePath: "/Volumes/docs"))
        check(share.parentURL == URL(string: "network://nas.local"), "path: a share's parent is its server")
        share.navigate(to: URL(filePath: "/Volumes/docs-old"))
        check(!names(share).contains("Network"), "path: similar name isn't in the share")
    }

    await test("servers with an IPv6 address") { _ in
        for (address, name) in [("smb://[fe80::1]/Docs", "fe80::1"), ("smb://[fe80::1%25en0]/Docs", "fe80::1%en0")] {
            let url = URL(string: address)!, host = url.host() ?? ""
            let server = URL(string: address.replacing("smb:", with: "network:").replacing("/Docs", with: ""))
            var share = NavigationState(url: URL(filePath: "/Volumes/docs"))
            share.networkMounts[URL(filePath: "/Volumes/docs")] = (hostname: host, shareName: "Docs")
            check(share.parentURL == server, "ipv6: a share's parent is its server \(share.parentURL?.absoluteString ?? "nil")")
            check(share.pathComponents.map(\.name) == ["Network", name, "Docs"] && share.pathComponents[1].url == server, "ipv6: path \(share.pathComponents)")
            let atServer = NavigationState(url: server!)
            check(atServer.pathComponents.map(\.name) == ["Network", name] && atServer.parentURL == URL(string: "network://"), "ipv6: path of the server")
            check(NetworkShare(id: "", name: "Docs", hostname: host, type: .smb).mountURL == url, "ipv6: address of a share")
            check(NetworkHost(id: "", name: name, hostname: host, services: []).networkURL == server, "ipv6: address of the server")
        }
        // Not an address at all, but nothing to crash over.
        var odd = NavigationState(url: URL(filePath: "/Volumes/docs"))
        odd.networkMounts[URL(filePath: "/Volumes/docs")] = (hostname: "a b", shareName: "Docs")
        check(odd.pathComponents.map(\.name) == ["Network", "a b", "Docs"] && odd.parentURL == URL(string: "network://"), "odd server name: leads to the Network list")
    }

    await test("opening several items") { box in
        for name in ["a.txt", "b.txt", "c.txt", "d.txt"] { try box.file(name) }
        try box.file("one/inside-one"); try box.file("two/inside-two")
        let pane = await open(box.root)
        var opened: [String] = []
        pane.openFile = { opened.append($0.lastPathComponent) }
        @MainActor func openItems(_ names: [String], clicked: String? = nil) async -> [String] {
            opened = []
            // Selected items come without an order.
            pane.openItems(Set(names.map { name in pane.displayItems.first { $0.fileItem.name == name }!.id }),
                           clicked: clicked.map { name in pane.displayItems.first { $0.fileItem.name == name }!.id })
            await waitUntilLoaded(pane)
            return opened
        }

        for _ in 0..<5 {
            let all = await openItems(["d.txt", "b.txt", "a.txt"], clicked: "b.txt")
            check(all == ["a.txt", "b.txt", "d.txt"], "open: every selected file, in the list's order \(all)")
        }
        let one = await openItems(["c.txt"])
        check(one == ["c.txt"], "open: a single file")
        let none = await openItems([])
        check(none.isEmpty && pane.currentURL.isSameLocation(as: box.root), "open: nothing selected")

        // A pane can show only one of the folders.
        let mixed = await openItems(["one", "two", "a.txt"], clicked: "two")
        check(mixed == ["a.txt"] && names(pane) == ["inside-two"], "open: files, and the folder that was clicked \(mixed) \(names(pane))")
        pane.goBack()
        await waitUntilLoaded(pane)
        check(names(pane).count == 6, "open: one step back from it \(names(pane))")
        _ = await openItems(["two", "one"])
        check(names(pane) == ["inside-one"], "open: the first folder if none was clicked \(names(pane))")
    }

    await test("folders stay open") { box in
        for name in ["one/a", "one/b", "two/c", "two/deep/d", "two/.hidden", "file.txt", "gone.txt"] { try box.file(name) }
        var alerts: [String] = []
        ConflictPrompt.answer = { alerts.append($0.messageText + " " + $0.informativeText); return .alertFirstButtonReturn }
        defer { ConflictPrompt.answer = nil }
        let pane = await open(box.root)
        let queue = FileOperationQueue(), pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pane.fileOperationQueue = queue
        pane.clipboardService = ClipboardService(pasteboard: pasteboard)
        @MainActor func item(_ name: String) -> FileItem? { pane.displayItems.first { $0.fileItem.name == name }?.fileItem }
        @MainActor func url(_ name: String) -> URL { item(name)?.url ?? box.url("missing/\(name)") }
        @MainActor func shown() -> [String] { pane.displayItems.map { String(repeating: ">", count: $0.depth) + $0.fileItem.name } }
        @MainActor func selected() -> [String] { pane.selectedItems.map(\.lastPathComponent).sorted() }
        /// Comes a moment after the row, or the list would ignore it.
        @MainActor func expectSelected(_ expected: [String], _ name: String) async {
            await waitUntil { selected() == expected }
            check(selected() == expected, "stay open: \(name) selected \(selected())")
        }
        /// The list must stay on screen, or it loses keyboard focus.
        @MainActor func expect(_ expected: [String], _ name: String) async {
            check(!pane.isLoading, "stay open: list isn't replaced after \(name)")
            await waitUntil { shown() == expected }
            check(shown() == expected, "stay open: \(name) \(shown())")
        }
        for (name, child) in [("one", "b"), ("two", "deep"), ("deep", "d")] {
            if let folder = item(name) { pane.toggleExpanded(folder) }
            await waitUntil { item(child) != nil }
        }
        await expect(["one", ">a", ">b", "two", ">deep", ">>d", ">c", "file.txt", "gone.txt"], "expanding")

        pane.renameItem(at: url("file.txt"), to: "new name.txt")
        await expect(["one", ">a", ">b", "two", ">deep", ">>d", ">c", "gone.txt", "new name.txt"], "renaming")
        await expectSelected(["new name.txt"], "renamed file")

        pane.renameItem(at: url("two"), to: "2")
        await expect(["2", ">deep", ">>d", ">c", "one", ">a", ">b", "gone.txt", "new name.txt"], "renaming an open folder")
        await expectSelected(["2"], "renamed folder")
        pane.renameItem(at: url("c"), to: "e")
        await expect(["2", ">deep", ">>d", ">e", "one", ">a", ">b", "gone.txt", "new name.txt"], "renaming in an open folder")
        await expectSelected(["e"], "renamed file in a folder")

        pane.createFolder(name: "folder")
        await expect(["2", ">deep", ">>d", ">e", "folder", "one", ">a", ">b", "gone.txt", "new name.txt"], "making a folder")
        await expectSelected(["folder"], "new folder")
        pane.createFile(name: "made.txt")
        await expect(["2", ">deep", ">>d", ">e", "folder", "one", ">a", ">b", "gone.txt", "made.txt", "new name.txt"], "making a file")
        await expectSelected(["made.txt"], "new file")

        pane.toggleHiddenFiles()
        await expect(["2", ">deep", ">>d", ">.hidden", ">e", "folder", "one", ">a", ">b", "gone.txt", "made.txt", "new name.txt"], "showing hidden files")
        check(selected() == ["made.txt"], "stay open: same selection with hidden files")
        pane.toggleHiddenFiles()
        // Twice in a row, so the first refresh is still busy at the second.
        pane.toggleSort(by: .name); pane.toggleSort(by: .name); pane.toggleSort(by: .name)
        await expect(["one", ">b", ">a", "folder", "2", ">deep", ">>d", ">e", "new name.txt", "made.txt", "gone.txt"], "sorting")
        check(selected() == ["made.txt"], "stay open: same selection after sorting")
        pane.toggleSort(by: .name)
        await expect(["2", ">deep", ">>d", ">e", "folder", "one", ">a", ">b", "gone.txt", "made.txt", "new name.txt"], "sorting back")

        pane.requestDelete([url("gone.txt")])
        pane.confirmDelete()
        await expect(["2", ">deep", ">>d", ">e", "folder", "one", ">a", ">b", "made.txt", "new name.txt"], "deleting")
        try box.file("elsewhere/pasted")
        pane.copyItems([box.url("elsewhere/pasted")])
        pane.pasteItems()
        await expect(["2", ">deep", ">>d", ">e", "elsewhere", "folder", "one", ">a", ">b", "made.txt", "new name.txt", "pasted"], "pasting")
        pane.selectedItems = [url("a"), url("b")]
        await pane.zipItems(pane.selectedItems)
        await expect(["2", ">deep", ">>d", ">e", "elsewhere", "folder", "one", ">a", ">b", "Archive.zip", "made.txt", "new name.txt", "pasted"], "compressing")
        await expectSelected(["Archive.zip"], "new archive")

        // One that's gone doesn't come back open.
        pane.requestDelete([url("one")])
        pane.confirmDelete()
        await expect(["2", ">deep", ">>d", ">e", "elsewhere", "folder", "Archive.zip", "made.txt", "new name.txt", "pasted"], "deleting an open folder")
        pane.createFolder(name: "one")
        await expectSelected(["one"], "new folder with an old name")
        check(!pane.expandedFolders.contains { $0.lastPathComponent == "one" }, "stay open: a new folder with the same name is closed")

        pane.createFile(name: ".secret")
        try? await Task.sleep(for: .milliseconds(400))
        pane.toggleHiddenFiles()
        await waitUntil { item(".secret") != nil }
        check(selected() == ["one"], "stay open: hidden new file isn't selected later \(selected())")
        check(alerts.isEmpty, "stay open: no alerts \(alerts)")
    }

    await test("selecting a new item") { box in
        try box.file("sub/old"); try box.file("other/x")
        let pane = await open(box.root)
        @MainActor func selected() -> [String] { pane.selectedItems.map(\.lastPathComponent).sorted() }
        // Before the folder has loaded.
        pane.navigate(to: box.url("sub"))
        pane.createFile(name: "early")
        await waitUntil { selected() == ["early"] }
        check(names(pane) == ["early", "old"] && selected() == ["early"], "select new: made while loading \(names(pane)) \(selected())")
        pane.selectedItems = []
        try box.file("sub/later")
        await waitUntil { names(pane).count == 3 }
        try? await Task.sleep(for: .milliseconds(200))
        check(names(pane).count == 3 && selected().isEmpty, "select new: not again at the next change \(names(pane)) \(selected())")

        // Gone from the folder before it's selected.
        pane.createFile(name: "x")
        pane.navigate(to: box.url("other"))
        await waitUntilLoaded(pane)
        try box.file("other/y")
        await waitUntil { names(pane).count == 2 }
        try? await Task.sleep(for: .milliseconds(200))
        check(names(pane) == ["x", "y"] && selected().isEmpty, "select new: nothing in another folder \(names(pane)) \(selected())")
    }

    await test("refresh command") { box in
        try box.file("closed/a")
        try box.chmod("closed", 0)
        defer { try? box.chmod("closed", 0o755) }
        let pane = await open(box.url("closed"))
        check(pane.errorMessage != nil, "refresh: folder can't be opened")
        try box.chmod("closed", 0o755)
        pane.refreshNow()
        await waitUntil { names(pane) == ["a"] }
        check(names(pane) == ["a"] && pane.errorMessage == nil, "refresh: tries again \(names(pane)) \(pane.errorMessage ?? "")")
    }

    await test("sizes of packages and folders") { box in
        try box.file("folder/App.app/Contents/Info.plist", String(repeating: "a", count: 3000))
        try box.file("folder/App.app/Contents/.hidden", String(repeating: "b", count: 200))
        try box.file("folder/App.app/Contents/.git/objects/x", String(repeating: "c", count: 10))
        try box.file("folder/file", String(repeating: "d", count: 5))
        try box.file("elsewhere/big", String(repeating: "e", count: 90_000))
        try FileManager.default.createSymbolicLink(at: box.url("folder/App.app/link"), withDestinationURL: box.url("elsewhere"))
        let pane = FileListViewModel(startURL: box.url("folder"))
        await pane.reload()
        let sizes = Dictionary(uniqueKeysWithValues: pane.items.map { ($0.name, $0.fileSizeDisplay) })
        check(pane.items.first { $0.name.hasPrefix("App") }?.isPackage == true, "sizes: a package")
        check(sizes["App.app"] == "--", "sizes: package has none in the list \(sizes)")
        check(sizes["file"]?.contains("5") == true, "sizes: file has one")
        let link = Int64("elsewhere".utf8.count + box.root.path.utf8.count + 1)
        let total = FileSystemService.totalSize(of: box.url("folder/App.app"))
        check(total == 3210 + link, "sizes: hidden files count, but not what links lead to \(total)")
    }
}
