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
}
