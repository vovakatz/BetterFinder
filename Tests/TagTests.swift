import Foundation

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
}
