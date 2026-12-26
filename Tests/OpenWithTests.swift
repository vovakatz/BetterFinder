import AppKit

func runOpenWithTests() async {
    await test("apps that can open a file") { box in
        let text = try box.file("a.txt", "a"), other = try box.file("b.TXT", "b"), page = try box.file("page.html", "<p>")
        let unknown = try box.file("c.bf-tests-unknown", "c")
        let system = NSWorkspace.shared
        func name(_ url: URL?) -> String { url?.deletingPathExtension().lastPathComponent ?? "" }

        let apps = OpenWith.apps(for: [text])
        check(apps.contains { $0.url.lastPathComponent == "TextEdit.app" && $0.name == "TextEdit" }, "open with: TextEdit for text \(apps.map(\.name))")
        check(apps.first?.isDefault == true && apps.first?.url == system.urlForApplication(toOpen: text), "open with: default first \(apps.first?.name ?? "")")
        check(apps.filter(\.isDefault).count == 1, "open with: one default")
        let rest = apps.dropFirst().map(\.name)
        check(rest == rest.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, "open with: others by name \(rest)")
        check(apps.count == Set(system.urlsForApplications(toOpen: text)).count, "open with: all of them \(apps.count)")
        check(!apps.contains { $0.name.hasSuffix(".app") }, "open with: names without .app")

        let forPage = Set(OpenWith.apps(for: [page]).map(\.url)), forText = Set(apps.map(\.url))
        let both = OpenWith.apps(for: [text, other, page])
        check(Set(both.map(\.url)) == forPage.intersection(forText) && !both.isEmpty, "open with: only apps for all of the files \(both.map(\.name))")
        let sameDefault = system.urlForApplication(toOpen: text) == system.urlForApplication(toOpen: page)
        check(both.contains(where: \.isDefault) == sameDefault, "open with: no default if they differ")
        check(OpenWith.apps(for: [unknown, text]).isEmpty == OpenWith.apps(for: [unknown]).isEmpty, "open with: unknown kind")
        check(OpenWith.apps(for: []).isEmpty, "open with: nothing selected")
    }

    await test("apps for many files") { box in
        let files = try Set((0..<3000).map { try box.file("\($0).txt") })
        let start = Date.now
        let apps = OpenWith.apps(for: files)
        let seconds = Date.now.timeIntervalSince(start)
        check(!apps.isEmpty && seconds < 1, "open with: 3,000 files at once \(seconds)")
    }

    await test("apps with the same name") { _ in
        func app(_ path: String, _ name: String) -> OpenWithApp { OpenWithApp(url: URL(fileURLWithPath: path), name: name) }
        let named = OpenWith.withUniqueNames([
            app("/Applications/Xcode.app", "Xcode"), app("/Applications/Safari.app", "Safari"), app(NSHomeDirectory() + "/Downloads/Xcode.app", "Xcode"),
        ])
        check(named.map(\.name) == ["Xcode (/Applications)", "Safari", "Xcode (~/Downloads)"], "open with: same name told apart \(named.map(\.name))")
    }

    await test("running apps") { _ in
        let running = OpenWith.runningApps()
        check(running.contains { $0.url.lastPathComponent == "Finder.app" }, "running: Finder \(running.count)")
        check(Set(running.map(\.url)).count == running.count, "running: each once")
    }

    await test("opening with an app that's gone") { box in
        var alerts: [String] = []
        ConflictPrompt.answer = { alerts.append($0.messageText); return .alertFirstButtonReturn }
        defer { ConflictPrompt.answer = nil }
        let pane = FileListViewModel(startURL: box.root)
        pane.openFiles([try box.file("a.txt")], with: box.url("Gone.app"))
        await waitUntil { !alerts.isEmpty }
        check(alerts == ["“a.txt” couldn’t be opened with “Gone”."], "open with: failure reported \(alerts)")
    }
}
