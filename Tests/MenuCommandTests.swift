import AppKit

private func names(_ pane: FileListViewModel) -> [String] { pane.displayItems.map(\.fileItem.name).sorted() }

private func open(_ url: URL) async -> FileListViewModel {
    let pane = FileListViewModel(startURL: url)
    await pane.reload()
    return pane
}

func runMenuCommandTests() async {
    await test("menu: going places") { box in
        try box.file("a/b/deep"); try box.file("a/in-a")
        let pane = await open(box.url("a/b"))
        check(!pane.canPerform(.goBack) && !pane.canPerform(.goForward) && pane.canPerform(.goToParent), "menu: only the parent at first")
        pane.perform(.goBack)
        check(pane.currentURL == box.url("a/b"), "menu: nowhere to go back to")

        pane.perform(.goToParent)
        await waitUntil { names(pane) == ["b", "in-a"] }
        check(names(pane) == ["b", "in-a"] && pane.canPerform(.goBack), "menu: parent folder \(names(pane))")
        pane.perform(.goBack)
        await waitUntil { names(pane) == ["deep"] }
        check(names(pane) == ["deep"] && pane.canPerform(.goForward) && !pane.canPerform(.goBack), "menu: back \(names(pane))")
        pane.perform(.goForward)
        await waitUntil { names(pane) == ["b", "in-a"] }
        check(names(pane) == ["b", "in-a"], "menu: forward \(names(pane))")

        check(!FileListViewModel(startURL: URL(filePath: "/")).canPerform(.goToParent), "menu: / has no parent")
        check(!FileListViewModel(startURL: URL(string: "network://")!).canPerform(.goToParent), "menu: the Network list has no parent")
        check(FileListViewModel(startURL: URL(string: "network://nas")!).canPerform(.goToParent), "menu: a server is in the Network list")
    }

    await test("menu: opening") { box in
        try box.file("a/in-a")
        let pane = await open(box.root)
        check(!pane.canPerform(.open), "menu: nothing to open")
        pane.selectedItems = Set(pane.items.map(\.id))
        check(pane.canPerform(.open), "menu: can open")
        pane.perform(.open)
        await waitUntil { names(pane) == ["in-a"] }
        check(names(pane) == ["in-a"], "menu: opens the folder \(names(pane))")
    }

    await test("menu: view") { box in
        try box.file("a"); try box.file(".hidden")
        let pane = await open(box.root)
        pane.setViewMode(.list)
        pane.perform(.showAsGallery)
        check(pane.viewMode == .thumbnails, "menu: gallery view")
        pane.perform(.showAsGallery)
        check(pane.viewMode == .thumbnails, "menu: gallery view again")
        pane.perform(.showAsList)
        check(pane.viewMode == .list, "menu: list view")

        let wasShowing = pane.showHiddenFiles
        pane.perform(.toggleHiddenFiles)
        await waitUntil { names(pane).contains(".hidden") != wasShowing }
        check(names(pane) == (wasShowing ? ["a"] : [".hidden", "a"]), "menu: hidden files \(names(pane))")
        pane.perform(.toggleHiddenFiles)
        await waitUntil { names(pane).contains(".hidden") == wasShowing }
        check(names(pane).contains(".hidden") == wasShowing, "menu: hidden files again \(names(pane))")

        pane.perform(.selectAll)
        check(pane.selectedItems == Set(pane.items.map(\.id)) && !pane.selectedItems.isEmpty, "menu: select all")
    }

    await test("menu: new folder") { box in
        try box.file("a")
        let pane = await open(box.root)
        check(pane.canPerform(.newFolder), "menu: can make a folder")
        pane.perform(.newFolder)
        check(pane.showNewFolder, "menu: asks for the folder's name")

        let server = FileListViewModel(startURL: URL(string: "network://")!)
        server.perform(.newFolder)
        check(!server.canPerform(.newFolder) && !server.showNewFolder, "menu: no new folder in the Network list")
    }

    await test("menu: tag view") { box in
        try box.file("a/b")
        let pane = await open(box.url("a"))
        // No file has this tag.
        pane.openTagQuery(FileTag(name: "bf-tests-\(UUID().uuidString)", color: .none))
        check(!pane.canPerform(.newFolder) && !pane.canPerform(.goToParent), "menu: no folder in a tag view")
        pane.perform(.newFolder)
        pane.perform(.goToParent)
        check(!pane.showNewFolder && pane.mode != .directory(pane.currentURL) && pane.currentURL == box.url("a"), "menu: tag view stays")
        check(pane.canPerform(.goBack), "menu: back from a tag view")
        pane.perform(.goBack)
        await waitUntil { names(pane) == ["b"] }
        check(names(pane) == ["b"] && pane.mode == .directory(pane.currentURL), "menu: back in the folder")
    }

    await test("menu: Quick Look") { box in
        for name in ["c", "a", "b", "folder/inside"] { try box.file(name) }
        let pane = await open(box.root)
        @MainActor func shown() -> [String] { pane.quickLookURLs.map(\.lastPathComponent) }
        check(shown().isEmpty && !pane.canPerform(.quickLook), "quick look: nothing selected")
        pane.selectedItems = Set(pane.items.map(\.id))
        let order = pane.displayItems.map(\.fileItem.name)
        check(shown() == order && pane.canPerform(.quickLook), "quick look: in the list's order \(shown())")
        pane.toggleSort(by: .name)
        await waitUntil { pane.displayItems.map(\.fileItem.name) != order }
        check(shown() == pane.displayItems.map(\.fileItem.name) && shown() != order, "quick look: follows the order \(shown())")
        pane.selectedItems = Set(pane.items.filter { $0.name == "b" }.map(\.id))
        check(shown() == ["b"], "quick look: only what's selected \(shown())")

        try FileManager.default.createSymbolicLink(at: box.url("link"), withDestinationURL: box.url("folder/inside"))
        try FileManager.default.createSymbolicLink(at: box.url("broken"), withDestinationURL: box.url("gone"))
        let link = QuickLookItem(box.url("link")), broken = QuickLookItem(box.url("broken"))
        check(link.previewItemURL.lastPathComponent == "inside" && link.previewItemTitle == "link", "quick look: a link shows its file, under its own name")
        check(broken.previewItemURL.lastPathComponent == "broken", "quick look: a broken link shows itself")

        let network = FileListViewModel(startURL: URL(string: "network://")!)
        network.selectedItems = [URL(string: "network://nas")!]
        check(network.quickLookURLs.isEmpty && !network.canPerform(.quickLook), "quick look: not for servers")
    }
}
