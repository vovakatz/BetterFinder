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
        try service.toggle(red, on: files)
        check(names(files[0]) == ["Blue", "Red"] && names(files[1]) == ["Red"], "choose tag: added to the rest")
        try service.toggle(red, on: files)
        check(names(files[0]) == ["Blue"] && names(files[1]).isEmpty, "choose tag: taken off all, others kept")
    }
}
