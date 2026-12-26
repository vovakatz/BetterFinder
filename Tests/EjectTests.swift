import AppKit

private func run(_ tool: String, _ arguments: [String]) -> String {
    let process = Process(), output = Pipe()
    process.executableURL = URL(filePath: tool)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return "" }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// Whether the image is still a disk, mounted or not.
private func isAttached(_ image: URL) -> Bool { run("/usr/bin/hdiutil", ["info"]).contains(image.path) }
private func isMounted(_ folder: URL) -> Bool { run("/sbin/mount", []).contains(folder.fullyResolvedPath + " (") }

/// Keeps something on the disk open until it's stopped.
private func start(_ tool: String, _ arguments: [String]) throws -> Process {
    let process = Process()
    process.executableURL = URL(filePath: tool)
    process.arguments = arguments
    process.standardInput = Pipe()
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    return process
}

func runEjectTests() async {
    let service = VolumeService()
    var alerts: [String] = []
    ConflictPrompt.answer = { alerts.append($0.messageText + " | " + $0.informativeText); return .alertFirstButtonReturn }
    defer { ConflictPrompt.answer = nil }
    @MainActor func item(_ url: URL, _ name: String = "bftests") -> SidebarItem {
        SidebarItem(id: url, name: name, icon: "externaldrive", category: .volumes)
    }

    await test("which volumes can be ejected") { box in
        func can(root: Bool = false, local: Bool = true, isInternal: Bool? = false, ejectable: Bool = false, removable: Bool = false) -> Bool {
            VolumeEjector.canEject(isRoot: root, isLocal: local, isInternal: isInternal, isEjectable: ejectable, isRemovable: removable)
        }
        check(can(), "can eject: a USB disk that doesn't call itself removable")
        check(can(isInternal: nil, ejectable: true, removable: true), "can eject: a disk image")
        check(can(isInternal: true, removable: true), "can eject: a card in the Mac's own slot")
        check(can(local: false, isInternal: nil), "can eject: a server's disk")
        check(!can(isInternal: true), "can't eject: another volume on the Mac's own disk")
        check(!can(root: true, isInternal: true) && !can(root: true, ejectable: true, removable: true), "can't eject: the disk macOS runs from")
        check(!VolumeEjector.canEject(URL(filePath: "/")), "can't eject: this Mac's startup disk")
        check(service.volumes.first { $0.url.path == "/" }?.canEject == false, "can't eject: no button for the startup disk")
        try await withVolume(box) { check(VolumeEjector.canEject(box.url("volume")), "can eject: a real disk image") }
    }

    await test("ejecting a disk") { box in
        for format in ["APFS", "HFS+"] {
            try? FileManager.default.removeItem(at: box.url("disk.dmg"))
            try await withVolume(box, size: "20m", format: format) {
                let task = Task { await service.eject(item(box.url("volume")), in: nil) }
                await waitUntil { !service.ejecting.isEmpty }
                check(service.ejecting == [box.url("volume")], "eject \(format): shown as busy")
                await service.eject(item(box.url("volume")), in: nil)
                await task.value
                check(!isMounted(box.url("volume")) && !isAttached(box.url("disk.dmg")), "eject \(format): the whole disk is gone")
                check(service.ejecting.isEmpty && alerts.isEmpty, "eject \(format): done, a second click does nothing \(alerts)")
            }
        }
        await service.eject(item(URL(filePath: "/Volumes/bf-tests-gone")), in: nil)
        check(alerts.isEmpty, "eject: already gone \(alerts)")
    }

    await test("ejecting a disk that's in use") { box in
        try await withVolume(box) {
            let file = try box.file("volume/a", "text"), folder = box.url("volume")
            var user = try start("/usr/bin/tail", ["-f", file.path])
            try await Task.sleep(for: .milliseconds(300))
            await service.eject(item(folder, "My Disk"), in: nil)
            await ConflictPrompt.waitForErrors()
            check(alerts == ["“My Disk” couldn’t be ejected. | “tail” is using it. Close what it has open there, and try again."], "in use: names the program \(alerts)")
            check(isMounted(folder) && box.read("volume/a") == "text" && service.ejecting.isEmpty, "in use: still there")
            user.terminate(); user.waitUntilExit()

            alerts = []
            user = try start("/bin/zsh", ["-f", "-c", "cd '\(folder.path)'; read"])
            try await Task.sleep(for: .milliseconds(300))
            await service.eject(item(folder, "My Disk"), in: nil)
            await ConflictPrompt.waitForErrors()
            check(alerts == ["“My Disk” couldn’t be ejected. | A terminal in BetterFinder is in a folder on it. Go to another folder there, and try again."], "in use: by the app's own terminal \(alerts)")
            user.terminate(); user.waitUntilExit()

            alerts = []
            await service.eject(item(folder), in: nil)
            check(!isAttached(box.url("disk.dmg")) && alerts.isEmpty, "in use: works afterwards \(alerts)")
        }
    }

    await test("ejecting one of two volumes") { box in
        // Not with -nobrowse, since hidden volumes don't count.
        let image = box.url("two.sparseimage"), first = try box.folder("one"), second = try box.folder("two")
        try hdiutil(["create", "-quiet", "-size", "1200m", "-type", "SPARSE", "-fs", "APFS", "-volname", "bftests1", image.path])
        try hdiutil(["attach", "-quiet", "-mountpoint", first.path, image.path])
        defer { for folder in [first, second] where isMounted(folder) { try? hdiutil(["detach", "-quiet", "-force", folder.path]) } }
        let container = run("/bin/df", [first.path]).firstMatch(of: try Regex("/dev/(disk[0-9]+)s", as: (Substring, Substring).self))?.1
        guard let container else { return check(false, "two volumes: found the disk") }
        _ = run("/usr/sbin/diskutil", ["apfs", "addVolume", String(container), "APFS", "bftests2", "-nomount"])
        _ = run("/usr/sbin/diskutil", ["mount", "-mountPoint", second.path, "\(container)s2"])
        guard isMounted(second) else { return check(false, "two volumes: made a second one") }

        await service.eject(item(first), in: nil)
        check(!isMounted(first) && isMounted(second), "two volumes: the other one stays")
        await service.eject(item(second), in: nil)
        check(!isMounted(second) && !isAttached(image), "two volumes: the last one ejects the disk")
        check(alerts.isEmpty, "two volumes: no errors \(alerts)")
    }

    await test("a pane whose disk is ejected") { box in
        try await withVolume(box) {
            try box.file("volume/sub/a")
            try FileManager.default.createSymbolicLink(at: box.url("link"), withDestinationURL: box.url("volume/sub"))
            let inside = FileListViewModel(startURL: box.url("volume/sub")), linked = FileListViewModel(startURL: box.url("link"))
            let top = FileListViewModel(startURL: box.url("volume")), outside = FileListViewModel(startURL: box.root)
            let panes = [inside, linked, top, outside]
            for pane in panes { await pane.reload() }
            inside.selectedItems = [box.url("volume/sub/a")]
            await service.eject(item(box.url("volume")), in: nil)
            check(!isMounted(box.url("volume")) && alerts.isEmpty, "pane: doesn't keep the disk busy \(alerts)")
            for pane in panes { pane.volumeWasEjected(box.url("volume")) }
            await waitUntil { panes.allSatisfy { !$0.isLoading } }
            let home = FileManager.default.homeDirectoryForCurrentUser
            check([inside, linked, top].allSatisfy { $0.currentURL.isSameLocation(as: home) }, "pane: goes home \([inside, linked, top].map(\.currentURL.path))")
            check(inside.selectedItems.isEmpty && outside.currentURL == box.root, "pane: others stay")
        }
    }
}
