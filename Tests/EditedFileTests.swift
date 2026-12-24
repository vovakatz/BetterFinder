import Foundation

private func edit(_ url: URL) throws -> EditedFile {
    let date = EditedFile.modificationDate(of: url)
    return EditedFile(url: url, text: try String(contentsOf: url, encoding: .utf8), date: date)
}

func runEditedFileTests() async {
    await test("edited file") { box in
        let file = try edit(try box.file("a.txt", "one"))
        try box.file("b.txt", "other")
        check(!file.hasChanges && !file.isChangedOnDisk, "edit: starts clean")
        file.text = "two"
        check(file.hasChanges && box.read("a.txt") == "one", "edit: not saved yet")
        try file.save()
        check(box.read("a.txt") == "two" && box.read("b.txt") == "other", "edit: saved to its own file")
        check(!file.hasChanges && !file.isChangedOnDisk, "edit: own save isn't an outside change")
    }

    await test("edited file changed by another program") { box in
        let file = try edit(try box.file("a.txt", "one"))
        file.text = "mine"
        try await Task.sleep(for: .milliseconds(20))
        try box.file("a.txt", "theirs")
        check(file.isChangedOnDisk && file.hasChanges, "outside change: noticed, edits kept")
        file.acceptChangeOnDisk()
        check(!file.isChangedOnDisk && file.hasChanges, "outside change: asked about once")
        try FileManager.default.removeItem(at: box.url("a.txt"))
        check(!file.isChangedOnDisk, "deleted file: nothing to overwrite")
        try file.save()
        check(box.read("a.txt") == "mine", "deleted file: saving brings it back")
    }

    await test("edited file that can't be saved") { box in
        let file = try edit(try box.file("locked/a.txt", "one"))
        file.text = "two"
        try box.chmod("locked", 0o555)
        defer { try? box.chmod("locked", 0o755) }
        check((try? file.save()) == nil, "failed save: reported")
        check(file.hasChanges && file.text == "two" && box.read("locked/a.txt") == "one", "failed save: edits kept")
    }
}
