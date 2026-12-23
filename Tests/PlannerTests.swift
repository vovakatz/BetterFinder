import Foundation

/// Answers conflicts from a list and records what was asked. Running out of answers cancels.
private final class Asker {
    var asked: [TransferConflict] = []
    var answers: [ConflictAnswer?]

    init(_ answers: ConflictAnswer?...) { self.answers = answers }

    func ask(_ conflict: TransferConflict) async -> ConflictAnswer? {
        asked.append(conflict)
        return answers.isEmpty ? nil : answers.removeFirst()
    }
}

private let keep = ConflictAnswer(choice: .keepBoth, applyToAll: false)
private let replace = ConflictAnswer(choice: .replace, applyToAll: false)
private let keepAll = ConflictAnswer(choice: .keepBoth, applyToAll: true)
private let replaceAll = ConflictAnswer(choice: .replace, applyToAll: true)

private func plan(
    _ sources: [URL], _ destination: URL, _ operation: FileOperationProgress.Operation, _ asker: Asker
) async -> [TransferItem]? {
    await TransferPlanner.plan(sources: sources, destination: destination, operation: operation, ask: asker.ask)
}

private func names(_ items: [TransferItem]?) -> [String]? { items?.map(\.destination.lastPathComponent) }

func runPlannerTests() async {
    await test("no conflict") { box in
        let source = try box.file("src/a.txt"), dest = try box.folder("dest")
        let asker = Asker()
        let items = await plan([source], dest, .copy, asker)
        check(asker.asked.isEmpty, "no conflict: not asked")
        check(items?.first?.destination.path == box.url("dest/a.txt").path, "no conflict: destination")
        check(items?.first?.replacesExisting == false, "no conflict: doesn't replace")
        check(!TransferPlanner.hasConflicts(sources: [source], destination: dest, operation: .copy), "no conflict: hasConflicts")
    }

    await test("keep both") { box in
        let source = try box.file("src/a.txt")
        try box.file("dest/a.txt"); try box.file("dest/a 2.txt")
        let items = await plan([source], box.url("dest"), .move, Asker(keep))
        check(names(items) == ["a 3.txt"], "keep both: next free number")
        check(items?.first?.replacesExisting == false, "keep both: doesn't replace")
        check(TransferPlanner.hasConflicts(sources: [source], destination: box.url("dest"), operation: .move), "keep both: hasConflicts")
    }

    await test("keep both avoids names of later sources") { box in
        let sources = [try box.file("src/a.txt"), try box.file("src/a 2.txt")]
        try box.file("dest/a.txt")
        let items = await plan(sources, box.url("dest"), .copy, Asker(keep))
        check(Set(names(items) ?? []) == ["a 3.txt", "a 2.txt"], "keep both: leaves a later source's name free")
    }

    await test("replace") { box in
        let source = try box.file("src/a.txt")
        try box.file("dest/a.txt")
        let asker = Asker(replace)
        let items = await plan([source], box.url("dest"), .copy, asker)
        check(names(items) == ["a.txt"] && items?.first?.replacesExisting == true, "replace: same name, replaces")
        check(asker.asked.first?.canReplace == true, "replace: allowed")
    }

    await test("asks for each when unchecked") { box in
        let sources = try ["a", "b", "c"].map { try box.file("src/\($0)") }
        for name in ["a", "b", "c"] { try box.file("dest/\(name)") }
        let asker = Asker(replace, keep, replace)
        let items = await plan(sources, box.url("dest"), .copy, asker)
        check(asker.asked.map(\.remaining) == [3, 2, 1], "unchecked: remaining counts down")
        check(names(items) == ["a", "b 2", "c"], "unchecked: each answer applied to its item")
    }

    await test("apply to all") { box in
        let sources = [try box.file("src/a"), try box.file("src/b"), try box.folder("src/c")]
        try box.file("dest/a"); try box.file("dest/b"); try box.folder("dest/c")
        let keeper = Asker(keepAll)
        check(names(await plan(sources, box.url("dest"), .copy, keeper)) == ["a 2", "b 2", "c 2"], "apply to all: keep both")
        check(keeper.asked.count == 1, "apply to all: asked once")
        let replacer = Asker(replaceAll)
        let items = await plan(sources, box.url("dest"), .copy, replacer)
        check(items?.count == 3 && items?.allSatisfy(\.replacesExisting) == true, "apply to all: replace covers folders")
        check(replacer.asked.count == 1, "apply to all: replace asked once")
    }

    await test("cancel") { box in
        let sources = [try box.file("src/a"), try box.file("src/b")]
        try box.file("dest/a"); try box.file("dest/b")
        check(await plan(sources, box.url("dest"), .move, Asker(replace, nil)) == nil, "cancel: returns nil")
        check(box.names("src") == ["a", "b"] && box.names("dest") == ["a", "b"], "cancel: disk unchanged")
    }

    await test("copy within a folder") { box in
        let source = try box.file("dir/a.txt")
        let asker = Asker()
        check(names(await plan([source], box.url("dir"), .copy, asker)) == ["a copy.txt"], "duplicate: first")
        try box.file("dir/a copy.txt")
        check(names(await plan([source], box.url("dir"), .copy, asker)) == ["a copy 2.txt"], "duplicate: second")
        check(asker.asked.isEmpty, "duplicate: not asked")
        check(!TransferPlanner.hasConflicts(sources: [source], destination: box.url("dir"), operation: .copy), "duplicate: no conflict")
    }

    await test("copy within a folder opened through a symlink") { box in
        let source = try box.file("dir/a.txt")
        try FileManager.default.createSymbolicLink(at: box.url("link"), withDestinationURL: box.url("dir"))
        check(names(await plan([source], box.url("link"), .copy, Asker())) == ["a copy.txt"], "duplicate: through a symlink")
    }

    await test("move within a folder") { box in
        let source = try box.file("dir/a.txt")
        check(await plan([source], box.url("dir"), .move, Asker()) == [], "move in place: nothing to do")
    }

    await test("existing folder contains the source") { box in
        let source = try box.folder("b/b")
        let asker = Asker(keep)
        let items = await plan([source], box.root, .move, asker)
        check(asker.asked.first?.canReplace == false, "contains source: can't replace")
        check(names(items) == ["b 2"], "contains source: can keep both")
    }

    await test("replace all skips items that can't be replaced") { box in
        let sources = [try box.file("x/a.txt"), try box.file("y/a.txt")]
        try box.file("dest/a.txt")
        let asker = Asker(replaceAll, keep)
        let items = await plan(sources, box.url("dest"), .move, asker)
        check(asker.asked.map(\.canReplace) == [true, false], "same name twice: second can't replace the first")
        check(names(items) == ["a.txt", "a 2.txt"], "same name twice: both kept")
    }

    await test("names differing by case") { box in
        let sources = [try box.file("x/A.txt"), try box.file("y/a.txt")]
        let asker = Asker(keep)
        let items = await plan(sources, try box.folder("dest"), .copy, asker)
        check(asker.asked.count == 1, "case: conflict")
        check(names(items) == ["A.txt", "a 2.txt"], "case: both kept")
    }

    await test("broken symlink in the way") { box in
        let source = try box.file("src/a")
        try box.folder("dest")
        try FileManager.default.createSymbolicLink(atPath: box.url("dest/a").path, withDestinationPath: "/nowhere")
        let asker = Asker(replace)
        _ = await plan([source], box.url("dest"), .copy, asker)
        check(asker.asked.count == 1 && asker.asked.first?.existingIsFolder == false, "broken link: conflict, not a folder")
    }

    await test("folder and package names") { box in
        let sources = [try box.folder("src/v1.2"), try box.folder("src/Notes.rtfd")]
        try box.folder("dest/v1.2"); try box.folder("dest/Notes.rtfd")
        let asker = Asker(keepAll)
        let items = await plan(sources, box.url("dest"), .copy, asker)
        check(Set(names(items) ?? []) == ["v1.2 2", "Notes 2.rtfd"], "folder: dots aren't an extension, packages keep theirs")
        let folderFlags = Dictionary(uniqueKeysWithValues: asker.asked.map { ($0.source.lastPathComponent, $0.existingIsFolder) })
        check(folderFlags["Notes.rtfd"] == false, "package: worded as a file")
    }
}
