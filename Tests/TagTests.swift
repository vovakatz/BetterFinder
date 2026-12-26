import AppKit

private let red = FileTag(name: "Red", color: .red)
private let blue = FileTag(name: "Blue", color: .blue)
private let work = FileTag(name: "bf-tests-work", color: .none)

private func names(_ url: URL) -> [String] {
    // A new URL, since one keeps the values it has read.
    TagService.shared.tags(for: URL(fileURLWithPath: url.path)).map(\.name).sorted()
}

func runTagTests() async {
    let service = TagService.shared

    await test("editing the tags of several files") { box in
        let a = try box.file("a"), b = try box.file("b"), c = try box.file("c")
        try service.setTags([red], on: [a])
        try service.setTags([blue, work], on: [b])
        let shown = [blue, work, red]

        try service.applyEdit(from: shown, to: shown, on: [a, b, c])
        check(names(a) == ["Red"] && names(b) == ["Blue", "bf-tests-work"] && names(c).isEmpty, "tag edit: nothing changed, nothing saved")

        let green = FileTag(name: "Green", color: .green)
        try service.applyEdit(from: shown, to: shown + [green], on: [a, b, c])
        check(names(a) == ["Green", "Red"] && names(b) == ["Blue", "Green", "bf-tests-work"] && names(c) == ["Green"], "tag edit: added to every file")

        try service.applyEdit(from: shown + [green], to: [red, green], on: [a, b, c])
        check(names(a) == ["Green", "Red"] && names(b) == ["Green"] && names(c) == ["Green"], "tag edit: removed only what was taken out")
    }

    await test("editing the tags of files that can't all be changed") { box in
        let files = try ["a", "b", "c"].map { try box.file($0) }
        try box.chmod("b", 0o444)
        var error: TagWriteError?
        do { try service.applyEdit(from: [], to: [red], on: files) } catch let caught as TagWriteError { error = caught }
        check(names(files[0]) == ["Red"] && names(files[2]) == ["Red"], "tag edit: carries on past a read-only file")
        check(error?.failures.map(\.0) == [files[1]] && error?.successes.count == 2, "tag edit: reports the one that failed")
    }

    for tagged in [false, true] {
        await test("choosing a tag for files that can't all be changed, \(tagged ? "taking it off" : "adding it")") { box in
            let files = try (1...10).map { try box.file("folder/\($0)") }
            let locked = files[3], others = files.filter { $0 != locked }
            if tagged { try service.setTags([red], on: files) }
            try box.chmod("folder/4", 0o444)
            let pane = FileListViewModel(startURL: box.url("folder"))
            await pane.reload()
            var alerts: [(title: String, message: String)] = []
            ConflictPrompt.answer = { alert in
                alerts.append((alert.messageText, alert.informativeText))
                return .alertFirstButtonReturn
            }
            defer { ConflictPrompt.answer = nil }

            await pane.toggleTagOnSelection(red, on: Set(pane.items.map(\.id)))
            let expected = tagged ? [] : ["Red"]
            check(others.allSatisfy { names($0) == expected }, "choose tag: the other nine changed \(others.map(names))")
            check(names(locked) == (tagged ? ["Red"] : []), "choose tag: read-only one didn't")
            let shown = Dictionary(uniqueKeysWithValues: pane.items.map { ($0.name, $0.tags.map(\.name)) })
            check(others.allSatisfy { shown[$0.lastPathComponent] == expected }, "choose tag: list shows it \(shown)")
            check(shown["4"] == names(locked), "choose tag: list shows the read-only one as it is")
            await waitUntil { !alerts.isEmpty }
            check(alerts.count == 1 && alerts[0].message.contains("“4”") && !alerts[0].message.contains("“5”"), "choose tag: alert names the one that failed \(alerts)")
        }
    }

    await test("choosing a tag that some of the files have") { box in
        let files = try ["a", "b"].map { try box.file($0) }
        try service.setTags([blue, red], on: [files[0]])
        check(service.namesOnAll(of: Set(files)).isEmpty && service.namesOnAll(of: []).isEmpty, "tags on all: none")
        try service.toggle(red, on: files)
        check(names(files[0]) == ["Blue", "Red"] && names(files[1]) == ["Red"], "choose tag: added to the rest")
        check(service.namesOnAll(of: Set(files)) == ["Red"] && service.namesOnAll(of: [files[0]]) == ["Blue", "Red"], "tags on all: shared ones")
        try service.toggle(red, on: files)
        check(names(files[0]) == ["Blue"] && names(files[1]).isEmpty, "choose tag: taken off all, others kept")
    }

    await test("colors of custom tags") { box in
        // A new name each time, since the app remembers colors.
        defer { UserDefaults.standard.removeObject(forKey: "seenTagColors") }
        let shop = "bf-tests-\(UUID().uuidString)", tag = FileTag(name: shop, color: .blue)
        let a = try box.file("folder/a"), b = try box.file("folder/b"), c = try box.file("folder/c")
        try saveEntries(["\(shop)\n4"], on: a)
        // As software that knows nothing about colors saves it.
        try saveEntries([shop, "bf-tests-plain\n0"], on: b)
        let pane = FileListViewModel(startURL: box.url("folder"))
        await pane.reload()
        @MainActor func shown(_ name: String) -> [FileTag] { pane.items.first { $0.name == name }?.tags ?? [] }
        check(shown("a") == [tag], "tag color: from the file \(shown("a"))")
        check(shown("b") == [tag, FileTag(name: "bf-tests-plain", color: .none)], "tag color: from another file \(shown("b"))")
        check(service.availableTags.contains(tag), "tag color: known when choosing tags")

        let row = Set(pane.items.filter { $0.name == "a" }.map(\.id))
        await pane.toggleTagOnSelection(red, on: row)
        check(entries(a) == ["\(shop)\n4", "Red\n6"], "tag color: kept when another is added \(entries(a))")
        check(shown("a") == [tag, red], "tag color: list keeps it \(shown("a"))")
        await pane.toggleTagOnSelection(red, on: row)
        check(entries(a) == ["\(shop)\n4"], "tag color: kept when another is taken off \(entries(a))")

        let known = service.availableTags.first { $0.name == shop } ?? work
        await pane.toggleTagOnSelection(known, on: [c])
        check(entries(c) == ["\(shop)\n4"], "tag color: saved with a new file \(entries(c))")
        let system = try URL(fileURLWithPath: c.path).resourceValues(forKeys: [.tagNamesKey, .labelNumberKey])
        check(system.tagNames == [shop] && system.labelNumber == 4, "tag color: macOS agrees \(system.tagNames ?? []) \(system.labelNumber ?? -1)")

        // What coming back to the app does.
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        check(service.availableTags.contains(tag), "tag color: still known after switching apps")
        check(service.resolve([FileTag(name: shop, color: .none)]) == [tag], "tag color: filled in for a file without one")
        try saveEntries(["\(shop)\n2"], on: c)
        check(service.tags(for: c) == [FileTag(name: shop, color: .green)], "tag color: the file's own comes first")
    }

    await test("labels, which older software uses") { box in
        let file = try box.file("a")
        // The first bytes say what kind of file it is.
        var info = [UInt8](repeating: 0, count: 32)
        info[0] = 0x54; info[9] = 4 << 1
        setxattr(file.path, "com.apple.FinderInfo", info, 32, 0, 0)
        func saved() -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 32)
            return getxattr(file.path, "com.apple.FinderInfo", &bytes, 32, 0, 0) == 32 ? bytes : []
        }
        check(names(file) == ["Blue"], "label: shown as a tag")
        try service.toggle(red, on: [file])
        check(names(file) == ["Blue", "Red"] && saved()[9] == 6 << 1, "label: follows the last color \(saved())")
        try service.setTags([], on: [file])
        check(names(file).isEmpty, "label: gone with the tags \(names(file))")
        check(saved().first == 0x54 && saved()[9] == 0, "label: rest is kept \(saved())")
        try service.setTags([work], on: [file])
        check(names(file) == [work.name] && saved()[9] == 0, "label: none without a color")
    }

    await test("why a file can't be tagged") { box in
        let file = try box.file("folder/a")
        try box.chmod("folder/a", 0o444)
        var messages: [String] = []
        do { try service.toggle(red, on: [file]) } catch let error as TagWriteError { messages = error.messages }
        check(messages.count == 1 && messages[0].contains("“a”") && messages[0].contains("permission"), "tag error: says why \(messages)")
    }
}

private let tagsAttribute = "com.apple.metadata:_kMDItemUserTags"

/// Each is a tag's name and the number of its color, on two lines.
private func saveEntries(_ entries: [String], on file: URL) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
    _ = data.withUnsafeBytes { setxattr(file.path, tagsAttribute, $0.baseAddress, $0.count, 0, 0) }
}

private func entries(_ file: URL) -> [String] {
    var bytes = [UInt8](repeating: 0, count: 4096)
    let count = getxattr(file.path, tagsAttribute, &bytes, bytes.count, 0, 0)
    return count > 0 ? (try? PropertyListSerialization.propertyList(from: Data(bytes.prefix(count)), format: nil)) as? [String] ?? [] : []
}
