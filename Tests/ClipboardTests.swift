import AppKit

/// A clipboard of our own, so the tests leave the real one alone.
private func withClipboard(_ body: (ClipboardService, NSPasteboard) async throws -> Void) async throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try await body(ClipboardService(pasteboard: pasteboard), pasteboard)
}

/// What another app does when files are copied in it.
private func copyElsewhere(_ urls: [NSURL], to pasteboard: NSPasteboard) {
    pasteboard.clearContents()
    pasteboard.writeObjects(urls)
}

func runClipboardTests() async {
    var alerts: [String] = []
    ConflictPrompt.answer = { alert in
        alerts.append(alert.messageText + " " + alert.informativeText)
        return .alertFirstButtonReturn
    }
    defer { ConflictPrompt.answer = nil }

    /// A new pane each time, since panes and windows share the clipboard.
    @MainActor func paste(from clipboard: ClipboardService, into folder: URL) async {
        let pane = FileListViewModel(startURL: folder), queue = FileOperationQueue()
        pane.clipboardService = clipboard
        pane.fileOperationQueue = queue
        pane.pasteItems()
        // Planning comes first, and nothing is queued if there's nothing to paste.
        for _ in 0..<20 where queue.current == nil { try? await Task.sleep(for: .milliseconds(5)) }
        await waitUntil { queue.current == nil }
    }

    await test("paste files copied in another app") { box in
        try await withClipboard { clipboard, pasteboard in
            let file = try box.file("from/a", "a"), folder = try box.folder("from/sub"), to = try box.folder("to")
            try box.file("from/sub/inside")
            check(!clipboard.canPaste, "empty clipboard: nothing to paste")
            // Finder refers to files by number rather than by path.
            let reference = (file as NSURL).fileReferenceURL()! as NSURL
            copyElsewhere([reference, folder as NSURL], to: pasteboard)
            clipboard.refresh()
            check(clipboard.canPaste, "copied elsewhere: Paste is offered")
            await paste(from: clipboard, into: to)
            check(box.names("to") == ["a", "sub"] && box.read("to/a") == "a" && box.names("to/sub") == ["inside"], "copied elsewhere: pasted \(box.names("to"))")
            check(box.names("from") == ["a", "sub"], "copied elsewhere: originals kept")
            check(clipboard.current?.isCut == false && clipboard.history.count == 1, "copied elsewhere: listed once pasted")
            await paste(from: clipboard, into: try box.folder("again"))
            check(box.names("again") == ["a", "sub"] && clipboard.history.count == 1, "copied elsewhere: pasted again, listed once")
        }
    }

    await test("something copied in another app after a cut") { box in
        try await withClipboard { clipboard, pasteboard in
            let cut = try box.file("from/cut"), other = try box.file("from/other"), to = try box.folder("to")
            clipboard.setCut([cut])
            copyElsewhere([other as NSURL], to: pasteboard)
            await paste(from: clipboard, into: to)
            check(box.names("to") == ["other"] && box.names("from") == ["cut", "other"], "newer copy: pasted, and the cut file stays \(box.names("to"))")

            clipboard.setCut([cut])
            pasteboard.clearContents()
            pasteboard.setString("text", forType: .string)
            await paste(from: clipboard, into: to)
            check(!clipboard.canPaste && box.names("to") == ["other"] && cut.itemExists, "newer text: nothing pasted")
            check(pasteboard.string(forType: .string) == "text", "newer text: still on the clipboard")
        }
    }

    await test("cut and paste") { box in
        try await withClipboard { clipboard, pasteboard in
            let to = try box.folder("to")
            clipboard.setCut([try box.file("from/a")])
            clipboard.refresh()
            check(clipboard.canPaste && clipboard.current?.isCut == true, "cut: still a cut after another app was in front")
            await paste(from: clipboard, into: to)
            check(box.names("to") == ["a"] && box.names("from").isEmpty, "cut: moved")
            check(!clipboard.canPaste && pasteboard.pasteboardItems?.isEmpty != false, "cut: off the clipboard, for other apps too")
        }
    }

    await test("window closed while a cut is waiting to be pasted") { box in
        try await withClipboard { clipboard, _ in
            for number in 0..<1500 { try box.file("busy/\(number)") }
            let queue = FileOperationQueue()
            queue.enqueue(items: [TransferItem(source: box.url("busy"), destination: box.url("busy 2"), replacing: nil)],
                          destination: box.root, operation: .copy) { _ in }
            var pane: FileListViewModel? = FileListViewModel(startURL: try box.folder("to"))
            weak let closed = pane
            pane?.clipboardService = clipboard
            pane?.fileOperationQueue = queue
            clipboard.setCut([try box.file("from/a")])
            pane?.pasteItems()
            await waitUntil { !queue.pending.isEmpty }
            pane = nil
            await waitUntil { closed == nil }
            check(closed == nil && !queue.pending.isEmpty, "window closed: gone before the paste starts")
            for _ in 0..<5 where queue.current != nil { await waitUntil { queue.current == nil } }
            check(box.names("to") == ["a"] && !clipboard.canPaste, "window closed: moved, and off the clipboard \(box.names("to"))")
        }
    }

    await test("clipboard changes while a cut is being pasted") { box in
        try await withClipboard { clipboard, pasteboard in
            let a = try box.file("from/a"), b = try box.file("from/b"), other = try box.file("from/other")
            clipboard.setCut([a, b])
            var entry = clipboard.current!
            clipboard.removeMoved([a], from: entry)
            check(clipboard.current?.urls == [b] && clipboard.current?.isCut == true, "partly moved: the rest stays cut")

            // Whether some of the cut is left or none of it.
            for moved in [[a], [a, b]] as [Set<URL>] {
                clipboard.setCut([a, b])
                entry = clipboard.current!
                copyElsewhere([other as NSURL], to: pasteboard)
                clipboard.removeMoved(moved, from: entry)
                let left = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]
                check(left?.map(\.lastPathComponent) == ["other"] && clipboard.canPaste, "copied meanwhile: left alone \(left ?? [])")
            }
        }
    }

    await test("paste something that's gone") { box in
        try await withClipboard { clipboard, pasteboard in
            let file = try box.file("from/gone")
            copyElsewhere([file as NSURL], to: pasteboard)
            try FileManager.default.removeItem(at: file)
            alerts = []
            await paste(from: clipboard, into: try box.folder("to"))
            await waitUntil { !alerts.isEmpty }
            check(alerts.count == 1 && alerts.first?.contains("gone") == true && box.names("to").isEmpty, "gone: reported \(alerts)")
        }
    }
}
