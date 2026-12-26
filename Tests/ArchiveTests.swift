import AppKit

private func entries(_ archive: URL) async -> [String] {
    let result = await ProcessRunner.run("/usr/bin/zipinfo", arguments: ["-1", archive.path])
    return result.stdout.split(separator: "\n").map(String.init)
        // ditto keeps extended attributes in a folder of their own.
        .filter { !$0.hasSuffix("/") && !$0.hasPrefix("__MACOSX/") }.sorted()
}

private func contents(_ archive: URL, _ entry: String) async -> String {
    await ProcessRunner.run("/usr/bin/unzip", arguments: ["-p", archive.path, entry]).stdout
}

func runArchiveTests() async {
    var alerts: [String] = []
    ConflictPrompt.answer = { alert in
        alerts.append(alert.messageText + " " + alert.informativeText)
        return .alertFirstButtonReturn
    }
    defer { ConflictPrompt.answer = nil }

    /// Compresses `paths` with "open" as the pane's folder, and returns the new archive.
    @MainActor func compress(_ paths: [String], in box: Sandbox) async -> URL? {
        alerts = []
        let pane = FileListViewModel(startURL: box.url("open"))
        let before = Set(box.names("open"))
        await pane.zipItems(Set(paths.map { box.url("open/\($0)") }))
        return Set(box.names("open")).subtracting(before).first.map { box.url("open/\($0)") }
    }

    await test("compress items from an expanded folder") { box in
        try box.file("open/notes.txt", "outer"); try box.file("open/other.txt"); try box.file("open/sub/notes.txt", "inner")
        let archive = await compress(["sub/notes.txt", "other.txt"], in: box)
        check(archive?.lastPathComponent == "Archive.zip", "compress: named")
        guard let archive else { return }
        check(await entries(archive) == ["other.txt", "sub/notes.txt"], "compress: the selected files \(await entries(archive))")
        check(await contents(archive, "sub/notes.txt") == "inner", "compress: the right one of two with the same name")
        check(alerts.isEmpty, "compress: no alert \(alerts)")
    }

    await test("compress items that are all in one expanded folder") { box in
        try box.file("open/sub/deep/a"); try box.file("open/sub/deep/b"); try box.file("open/a")
        guard let archive = await compress(["sub/deep/a", "sub/deep/b"], in: box) else { return check(false, "compress in one folder: made") }
        check(await entries(archive) == ["a", "b"], "compress in one folder: without the folders above \(await entries(archive))")
    }

    await test("compress one item") { box in
        try box.file("open/sub/notes.txt", "text"); try box.folder("open/sub/empty")
        guard let file = await compress(["sub/notes.txt"], in: box) else { return check(false, "compress one file: made \(alerts)") }
        check(file.lastPathComponent == "notes.zip", "compress one file: named after it")
        check(await entries(file) == ["notes.txt"], "compress one file: without its folder \(await entries(file))")
        guard let folder = await compress(["sub"], in: box) else { return check(false, "compress one folder: made \(alerts)") }
        check(folder.lastPathComponent == "sub.zip", "compress one folder: named after it")
        check(await entries(folder) == ["sub/notes.txt"], "compress one folder: keeps its name \(await entries(folder))")
    }

    await test("compress a folder and something in it") { box in
        try box.file("open/sub/a"); try box.file("open/sub/b"); try box.file("open/c")
        guard let archive = await compress(["sub", "sub/a", "c"], in: box) else { return check(false, "compress nested: made") }
        check(await entries(archive) == ["c", "sub/a", "sub/b"], "compress nested: each once \(await entries(archive))")
    }

    await test("compress items with odd names") { box in
        for name in ["-r", "--help", "a*b", "[x]", "it's \"q\"", "@"] { try box.file("open/\(name)") }
        guard let archive = await compress(["-r", "--help", "a*b", "[x]", "it's \"q\"", "@"], in: box) else { return check(false, "compress odd names: made \(alerts)") }
        check(await entries(archive) == ["--help", "-r", "@", "[x]", "a*b", "it's \"q\""], "compress odd names: all there \(await entries(archive))")
        guard let single = await compress(["-r"], in: box) else { return check(false, "compress one odd name: made \(alerts)") }
        check(await entries(single) == ["-r"], "compress one odd name: there")
    }

    await test("compress something that's gone") { box in
        try box.file("open/a"); try box.file("open/b")
        let archive = await compress(["a", "b", "gone"], in: box)
        check(archive != nil && alerts.count == 1 && alerts.first?.contains("“gone”") == true, "compress missing: reported \(alerts)")
    }

    await test("compress files that can't be read") { box in
        try box.file("open/a"); try box.file("open/secret"); try box.chmod("open/secret", 0)
        _ = await compress(["a", "secret"], in: box)
        check(alerts.count == 1 && alerts.first?.contains("“secret”") == true, "compress unreadable: reported \(alerts)")
    }
}
