import Foundation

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
        pane.createFolder(name: "new")
        var sawFolder = false
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(10))
            if !names(pane).isEmpty { sawFolder = true }
        }
        check(!sawFolder && pane.mode == .tagQuery(tag), "tag view: new folder doesn't replace results")
        check(box.names("b").contains("new"), "tag view: folder still created")

        check(pane.canGoBack, "tag view: can go back")
        pane.goBack()
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-b", "new"] && isShowingFolder(pane), "tag view: back returns to the folder it was opened from")
        pane.goBack()
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-a"], "tag view: not added to the history")

        pane.openTagQuery(tag)
        pane.goForward()
        await waitUntilLoaded(pane)
        check(names(pane) == ["in-b", "new"] && isShowingFolder(pane), "tag view: forward leaves it")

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
}
