import AppKit

private let colorNames: [(NSColor, String)] = [
    (.systemBlue, "keyword"), (.systemRed, "string"), (.systemGreen, "comment"), (.systemOrange, "number"),
    (.systemPurple, "accent"), (.systemTeal, "property"), (.secondaryLabelColor, "symbol"),
]

/// A text view in a window, as in the Preview panel.
private struct Editor {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    let textView = NSTextView(usingTextLayoutManager: false)
    let colorer: SyntaxColorer

    init(_ text: String, _ language: SyntaxLanguage?) {
        let scrollView = NSScrollView(frame: window.contentLayoutRect)
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.font = SyntaxHighlighter.font
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.frame = scrollView.bounds
        scrollView.documentView = textView
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        colorer = SyntaxColorer(textView: textView)
        colorer.language = language
        textView.string = text
        window.layoutIfNeeded()
        colorer.textChanged()
    }

    /// The color of the first character of `text`, looking from `start`.
    func color(of text: String, from start: Int = 0) -> String {
        // A copy of the text would be slow, and look like a freeze.
        let all = textView.textStorage!.mutableString
        let found = all.range(of: text, options: .literal, range: NSRange(location: start, length: all.length - start))
        guard found.location != NSNotFound else { return "not found" }
        let color = textView.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: found.location, effectiveRange: nil) as? NSColor
        return color.map { color in colorNames.first { $0.0 == color }?.1 ?? "unknown" } ?? "-"
    }

    func colors(_ texts: [String]) -> [String] { texts.map { color(of: $0) } }

    func type(_ text: String, at location: Int, replacing length: Int = 0) {
        textView.setSelectedRange(NSRange(location: location, length: length))
        textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        colorer.textChanged()
    }
}

/// The longest time that nothing else could happen in the app while `body` ran
/// and for as long as `isDone` is false.
private func longestFreeze(_ body: () -> Void, until isDone: () -> Bool) async -> Duration {
    let clock = ContinuousClock()
    var longest = clock.measure(body)
    for _ in 0..<2000 where !isDone() {
        let start = clock.now
        try? await Task.sleep(for: .milliseconds(1))
        longest = max(longest, start.duration(to: clock.now))
    }
    return longest
}

private func makeJSON(bytes: Int, separator: String) -> String {
    var lines: [String] = [], size = 0
    while size < bytes {
        lines.append(#"  {"id": \#(lines.count), "name": "item \#(lines.count)", "ok": true, "tags": ["a", "b"], "v": -1.5e3}"#)
        size += lines.last!.utf8.count + 2
    }
    return "[" + separator + lines.joined(separator: "," + separator) + separator + "]"
}

func runSyntaxTests() async {
    await test("colors") { _ in
        let samples: [(SyntaxLanguage, String, [String: String])] = [
            (.json, #"{"key": "a 12 true", "n": -3.5, "ok": true}"#,
             ["\"key": "property", "\"a 12": "string", "12": "string", "-3.5": "number", "true}": "accent", "{": "symbol"]),
            (.python, "# its 1\nx = 'a # b' + 2\ndef f(): return None\n",
             ["# its": "comment", "1": "comment", "'a": "string", "# b": "string", "2": "number", "def": "keyword", "None": "accent", "x =": "-"]),
            (.swift, "let a = \"// no\"\n/* let */ func b() { 7 } // yes 5\n",
             ["let a": "keyword", "// no": "string", "// yes": "comment", "5": "comment", "let */": "comment", "func": "keyword", "7": "number"]),
            (.sql, "SELECT 'it''s' -- from\nFROM x", ["SELECT": "keyword", "'it": "string", "from": "comment", "FROM": "keyword", "x": "-"]),
            (.xml, "<a b=\"1\"><!-- <c> --></a>", ["a b": "keyword", "b=": "property", "\"1": "string", "<c>": "comment", "<": "symbol"]),
            (.markdown, "# Title\n- one\n`# not` [a](b)\n", ["# Title": "keyword", "- one": "accent", "# not": "string", "[a]": "property"]),
            (.shell, "if [ $HOME ]; then echo \"if\" # if\nfi", ["if [": "keyword", "$HOME": "accent", "\"if": "string", "# if": "comment", "fi": "keyword"]),
        ]
        for (language, text, expected) in samples {
            let editor = Editor(text, language)
            await waitUntil { expected.allSatisfy { editor.color(of: $0.key) == $0.value } }
            for (part, color) in expected.sorted(by: { $0.key < $1.key }) {
                check(editor.color(of: part) == color, "colors: \(language) \(part) is \(editor.color(of: part)), not \(color)")
            }
        }
        let plain = Editor("let 1", nil)
        try? await Task.sleep(for: .milliseconds(50))
        check(plain.color(of: "let") == "-", "colors: none without a language \(plain.color(of: "let"))")
    }

    for (name, separator) in [("many lines", "\n"), ("one line", "")] {
        await test("large file, \(name)") { _ in
            let text = makeJSON(bytes: 900_000, separator: separator)
            var editor: Editor!
            let opening = await longestFreeze({ editor = Editor(text, .json) }, until: { editor.color(of: "\"id\"") == "property" })
            check(editor.color(of: "\"id\"") == "property", "large \(name): colored")
            check(opening < .seconds(1), "large \(name): opening doesn't freeze the app (\(opening))")

            let typing = await longestFreeze({ editor.type("\"new\": 1, ", at: 5 + separator.utf16.count) }, until: { editor.color(of: "\"new\"") == "property" })
            check(editor.color(of: "\"new\"") == "property", "large \(name): typed text colored")
            check(typing < .seconds(1), "large \(name): typing doesn't freeze the app (\(typing))")
        }
    }

    await test("scrolling through a large file") { _ in
        let editor = Editor(makeJSON(bytes: 300_000, separator: "\n"), .json)
        await waitUntil { editor.color(of: "\"id\"") == "property" }
        let middle = 150_000, end = (editor.textView.string as NSString).length - 60
        for (name, place) in [("middle", middle), ("end", end), ("start", 0)] {
            editor.textView.scrollRangeToVisible(NSRange(location: place, length: 1))
            editor.window.layoutIfNeeded()
            await waitUntil { editor.color(of: "\"tags\"", from: place) == "property" || place == end }
            check(place == end || editor.color(of: "\"tags\"", from: place) == "property", "scrolling: \(name) colored")
            check(editor.color(of: "-1.5e3", from: place) == "number", "scrolling: \(name) numbers colored")
        }
    }

    await test("typing") { _ in
        let editor = Editor("let a = 1\nlet b = 2\n", .swift)
        await waitUntil { editor.color(of: "let") == "keyword" }
        // Changes the color of everything after it, until it's closed.
        editor.type("/* ", at: 0)
        await waitUntil { editor.color(of: "/*") == "comment" }
        check(editor.colors(["let a", "let b"]) == ["keyword", "keyword"], "typing: comment not closed yet \(editor.colors(["let a", "let b"]))")
        editor.type("*/", at: (editor.textView.string as NSString).length)
        await waitUntil { editor.color(of: "let b") == "comment" }
        check(editor.colors(["let a", "1", "let b", "2"]) == Array(repeating: "comment", count: 4), "typing: all in the comment \(editor.colors(["let a", "1", "let b", "2"]))")
        editor.type("", at: 0, replacing: 1)
        await waitUntil { editor.color(of: "let b") == "keyword" }
        check(editor.colors(["let a", "1", "let b", "2"]) == ["keyword", "number", "keyword", "number"], "typing: comment gone \(editor.colors(["let a", "1", "let b", "2"]))")
        // Faster than the colors can be found.
        for (index, letter) in "\"let\" ".enumerated() { editor.type(String(letter), at: index) }
        await waitUntil { editor.color(of: "\"let") == "string" }
        check(editor.colors(["\"let", "let a"]) == ["string", "keyword"], "typing: right after fast typing \(editor.colors(["\"let", "let a"]))")
        check(editor.textView.selectedRange().location == 6, "typing: cursor stays \(editor.textView.selectedRange())")
    }
}
