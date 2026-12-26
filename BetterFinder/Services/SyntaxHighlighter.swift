import AppKit
import UniformTypeIdentifiers

nonisolated enum SyntaxLanguage: Sendable {
    case python
    case sql
    case json
    case swift
    case javascript
    case typescript
    case xml
    case yaml
    case markdown
    case shell

    static func detect(url: URL, utType: UTType) -> SyntaxLanguage? {
        switch url.pathExtension.lowercased() {
        case "py", "pyw":
            return .python
        case "sql":
            return .sql
        case "json", "geojson", "jsonl":
            return .json
        case "swift":
            return .swift
        case "js", "jsx", "mjs", "cjs":
            return .javascript
        case "ts", "tsx":
            return .typescript
        case "xml", "html", "htm", "plist", "xhtml":
            return .xml
        case "yaml", "yml":
            return .yaml
        case "md", "markdown":
            return .markdown
        case "sh", "bash", "zsh", "command":
            return .shell
        default:
            break
        }

        if utType.conforms(to: .json) {
            return .json
        }
        if utType.conforms(to: .xml) || utType.conforms(to: .propertyList) {
            return .xml
        }
        if utType.conforms(to: .yaml) {
            return .yaml
        }

        return nil
    }
}

/// Finds the colors for code. Safe to use in the background.
nonisolated enum SyntaxHighlighter {
    struct Run: Sendable {
        let range: NSRange
        let color: NSColor
    }

    private struct Rule {
        let regex: NSRegularExpression
        let color: NSColor
    }

    private struct Definition {
        /// Strings and comments. Nothing inside them gets another color.
        let protectedRules: [Rule]
        let regularRules: [Rule]
    }

    static let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)

    private static let keywordColor = NSColor.systemBlue
    private static let stringColor = NSColor.systemRed
    private static let commentColor = NSColor.systemGreen
    private static let numberColor = NSColor.systemOrange
    private static let accentColor = NSColor.systemPurple
    private static let propertyColor = NSColor.systemTeal
    private static let symbolColor = NSColor.secondaryLabelColor

    /// The colored parts of `text`, one list for each rule, in the order to
    /// apply them. Within a list they're sorted and don't overlap. Returns nil
    /// if the task is cancelled.
    static func runs(in text: String, language: SyntaxLanguage) -> [[Run]]? {
        let definition = definition(for: language)
        let everything = NSRange(location: 0, length: text.utf16.count)
        var protected: [NSRange] = []
        var result: [[Run]] = []

        for (index, rule) in (definition.protectedRules + definition.regularRules).enumerated() {
            guard !Task.isCancelled else { return nil }
            let ranges = outside(protected, rule.regex.matches(in: text, range: everything).map(\.range))
            if index < definition.protectedRules.count {
                protected = (protected + ranges).sorted { $0.location < $1.location }
            }
            result.append(ranges.map { Run(range: $0, color: rule.color) })
        }
        return result
    }

    /// The part of a sorted list of runs that touches `range`.
    static func runs(_ runs: [Run], touching range: NSRange) -> ArraySlice<Run> {
        let start = firstIndex(in: runs) { $0.range.upperBound > range.location }
        let end = firstIndex(in: runs) { $0.range.location >= range.upperBound }
        return runs[start..<max(start, end)]
    }

    /// Leaves out the ranges that overlap a protected one. Both lists are
    /// sorted, so one pass is enough even when each has 100,000 ranges.
    private static func outside(_ protected: [NSRange], _ ranges: [NSRange]) -> [NSRange] {
        var next = 0
        return ranges.filter { range in
            while next < protected.count, protected[next].upperBound <= range.location { next += 1 }
            return next == protected.count || protected[next].location >= range.upperBound
        }
    }

    /// Binary search for where `condition` starts to hold.
    private static func firstIndex(in runs: [Run], where condition: (Run) -> Bool) -> Int {
        var low = 0, high = runs.count
        while low < high {
            let middle = (low + high) / 2
            if condition(runs[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    private static func definition(for language: SyntaxLanguage) -> Definition {
        switch language {
        case .python:
            return Definition(
                protectedRules: [
                    rule(#"(?s)(?:[rubf]|br|rb|fr|rf)?\"\"\".*?\"\"\"|(?:[rubf]|br|rb|fr|rf)?'''.*?'''"#, color: stringColor, options: [.caseInsensitive]),
                    rule(#"(?:[rubf]|br|rb|fr|rf)?\"(?:\\.|[^\"\\])*\"|(?:[rubf]|br|rb|fr|rf)?'(?:\\.|[^'\\])*'"#, color: stringColor, options: [.caseInsensitive]),
                    rule(#"#.*$"#, color: commentColor, options: [.anchorsMatchLines]),
                ],
                regularRules: [
                    keywordRule(["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "match", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield"], color: keywordColor),
                    keywordRule(["False", "None", "True"], color: accentColor),
                    rule(#"(?m)@[A-Za-z_][A-Za-z0-9_]*"#, color: accentColor),
                    rule(#"\b\d+(?:\.\d+)?\b"#, color: numberColor),
                ]
            )
        case .sql:
            return Definition(
                protectedRules: [
                    rule(#"'(?:''|[^'])*'"#, color: stringColor),
                    rule(#"/\*[\s\S]*?\*/"#, color: commentColor),
                    rule(#"--.*$"#, color: commentColor, options: [.anchorsMatchLines]),
                ],
                regularRules: [
                    keywordRule(["select", "from", "where", "join", "left", "right", "inner", "outer", "full", "on", "as", "group", "by", "order", "having", "limit", "offset", "insert", "into", "values", "update", "set", "delete", "create", "alter", "drop", "table", "view", "index", "distinct", "union", "all", "and", "or", "not", "null", "is", "in", "exists", "case", "when", "then", "else", "end"], color: keywordColor, options: [.caseInsensitive]),
                    rule(#"\b\d+(?:\.\d+)?\b"#, color: numberColor),
                ]
            )
        case .json:
            return Definition(
                protectedRules: [
                    rule(#""(?:\\.|[^"\\])*"(?=\s*:)"#, color: propertyColor),
                    rule(#""(?:\\.|[^"\\])*""#, color: stringColor),
                ],
                regularRules: [
                    keywordRule(["true", "false", "null"], color: accentColor),
                    rule(#"-?\b(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#, color: numberColor),
                    rule(#"[{}\[\]:,]"#, color: symbolColor),
                ]
            )
        case .swift:
            return Definition(
                protectedRules: [
                    rule(#"(?s)\"\"\".*?\"\"\""#, color: stringColor),
                    rule(#""(?:\\.|[^"\\])*""#, color: stringColor),
                    rule(#"/\*[\s\S]*?\*/"#, color: commentColor),
                    rule(#"//.*$"#, color: commentColor, options: [.anchorsMatchLines]),
                ],
                regularRules: [
                    keywordRule(["actor", "as", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue", "default", "defer", "do", "else", "enum", "extension", "fallthrough", "false", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "let", "nil", "private", "protocol", "public", "repeat", "return", "self", "static", "struct", "switch", "throw", "throws", "true", "try", "var", "where", "while"], color: keywordColor),
                    rule(#"@[A-Za-z_][A-Za-z0-9_]*"#, color: accentColor),
                    rule(#"\b\d+(?:\.\d+)?\b"#, color: numberColor),
                ]
            )
        case .javascript:
            return Definition(
                protectedRules: [
                    rule(#"(?s)`(?:\\.|[^`\\])*`"#, color: stringColor),
                    rule(#""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#, color: stringColor),
                    rule(#"/\*[\s\S]*?\*/"#, color: commentColor),
                    rule(#"//.*$"#, color: commentColor, options: [.anchorsMatchLines]),
                ],
                regularRules: [
                    keywordRule(["break", "case", "catch", "class", "const", "continue", "default", "delete", "else", "export", "extends", "false", "finally", "for", "function", "if", "import", "in", "let", "new", "null", "return", "switch", "this", "throw", "true", "try", "typeof", "undefined", "var", "while", "yield"], color: keywordColor),
                    rule(#"\b\d+(?:\.\d+)?\b"#, color: numberColor),
                ]
            )
        case .typescript:
            return Definition(
                protectedRules: [
                    rule(#"(?s)`(?:\\.|[^`\\])*`"#, color: stringColor),
                    rule(#""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#, color: stringColor),
                    rule(#"/\*[\s\S]*?\*/"#, color: commentColor),
                    rule(#"//.*$"#, color: commentColor, options: [.anchorsMatchLines]),
                ],
                regularRules: [
                    keywordRule(["any", "as", "async", "await", "boolean", "break", "case", "catch", "class", "const", "continue", "declare", "default", "else", "enum", "export", "extends", "false", "finally", "for", "from", "function", "if", "implements", "import", "in", "infer", "interface", "keyof", "let", "module", "namespace", "never", "new", "null", "number", "private", "protected", "public", "readonly", "return", "static", "string", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "void", "while"], color: keywordColor),
                    rule(#"\b\d+(?:\.\d+)?\b"#, color: numberColor),
                ]
            )
        case .xml:
            return Definition(
                protectedRules: [
                    rule(#"<!--[\s\S]*?-->"#, color: commentColor),
                    rule(#""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#, color: stringColor),
                ],
                regularRules: [
                    rule(#"</?[A-Za-z_][A-Za-z0-9:._-]*"#, color: keywordColor),
                    rule(#"\b[A-Za-z_][A-Za-z0-9:._-]*(?=\=)"#, color: propertyColor),
                    rule(#"[<>/=]"#, color: symbolColor),
                ]
            )
        case .yaml:
            return Definition(
                protectedRules: [
                    rule(#""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#, color: stringColor),
                    rule(#"#.*$"#, color: commentColor, options: [.anchorsMatchLines]),
                ],
                regularRules: [
                    rule(#"(?m)^[ \t-]*[A-Za-z0-9_.\"'/-]+(?=\s*:)"#, color: propertyColor),
                    keywordRule(["true", "false", "null", "~", "yes", "no", "on", "off"], color: accentColor, options: [.caseInsensitive]),
                    rule(#"\b\d+(?:\.\d+)?\b"#, color: numberColor),
                    rule(#"(?m)^[ \t-]*-"#, color: symbolColor),
                ]
            )
        case .markdown:
            return Definition(
                protectedRules: [
                    rule(#"(?s)```.*?```"#, color: stringColor),
                    rule(#"`[^`\n]+`"#, color: stringColor),
                ],
                regularRules: [
                    rule(#"(?m)^#{1,6}\s.+$"#, color: keywordColor),
                    rule(#"(?m)^\s*[-*+]\s.+$"#, color: accentColor),
                    rule(#"(?m)^\s*\d+\.\s.+$"#, color: accentColor),
                    rule(#"\[[^\]]+\]\([^)]+\)"#, color: propertyColor),
                ]
            )
        case .shell:
            return Definition(
                protectedRules: [
                    rule(#""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#, color: stringColor),
                    rule(#"#.*$"#, color: commentColor, options: [.anchorsMatchLines]),
                ],
                regularRules: [
                    keywordRule(["if", "then", "else", "elif", "fi", "for", "while", "do", "done", "case", "esac", "function", "in"], color: keywordColor),
                    rule(#"\$[A-Za-z_][A-Za-z0-9_]*|\$\{[^}]+\}"#, color: accentColor),
                    rule(#"\b\d+(?:\.\d+)?\b"#, color: numberColor),
                ]
            )
        }
    }

    private static func keywordRule(_ keywords: [String], color: NSColor, options: NSRegularExpression.Options = []) -> Rule {
        let escapedKeywords = keywords.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return rule("\\b(?:\(escapedKeywords))\\b", color: color, options: options)
    }

    private static func rule(_ pattern: String, color: NSColor, options: NSRegularExpression.Options = []) -> Rule {
        Rule(regex: try! NSRegularExpression(pattern: pattern, options: options), color: color)
    }
}

/// Colors the code in a text view as it's edited and scrolled.
///
/// The colors are found in the background and given only to the text on screen,
/// because giving a 1 MB file all of its colors takes seconds.
///
/// Needs TextKit 1. TextKit 2 draws whole paragraphs, even when only a part is
/// on screen, and JSON files often have everything in one.
final class SyntaxColorer {
    var language: SyntaxLanguage?

    private weak var textView: NSTextView?
    /// Nil until they've been found for the current text.
    private var runs: [[SyntaxHighlighter.Run]]?
    /// The text that has its colors.
    private var colored = NSRange(location: 0, length: 0)
    private var task: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// The text view has to be in its scroll view already.
    init(textView: NSTextView) {
        self.textView = textView
        guard let clipView = textView.enclosingScrollView?.contentView else { return }
        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true
        observers = [
            NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clipView, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.colorVisibleText() }
            },
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clipView, queue: nil) { [weak self] _ in
                // The text view gets its new width only after this.
                Task { @MainActor in self?.colorVisibleText() }
            },
        ]
    }

    isolated deinit {
        task?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Call after every change to the text or the language. Text that's already
    /// colored keeps its colors until the new ones are found.
    func textChanged() {
        task?.cancel()
        runs = nil
        colored = NSRange(location: 0, length: 0)
        guard let textView else { return }
        guard let language else {
            runs = []
            colorVisibleText()
            return
        }

        let text = textView.string
        task = Task { [weak self] in
            let search = Task.detached(priority: .userInitiated) { SyntaxHighlighter.runs(in: text, language: language) }
            let found = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
            guard !Task.isCancelled, let self, let found else { return }
            runs = found
            colorVisibleText()
        }
    }

    private func colorVisibleText() {
        guard let runs, let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        let origin = textView.textContainerOrigin
        let glyphs = layoutManager.glyphRange(
            forBoundingRect: textView.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y),
            in: container
        )
        let visible = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        guard visible.length > 0, NSIntersectionRange(visible, colored) != visible else { return }

        // Some more on either side, so that not every bit of scrolling needs this.
        let start = max(0, visible.location - visible.length)
        let end = min((textView.string as NSString).length, visible.upperBound + visible.length)
        let range = NSRange(location: start, length: end - start)

        // Unlike the text's own attributes, these don't affect its layout.
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        for rule in runs {
            for run in SyntaxHighlighter.runs(rule, touching: range) {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: run.color, forCharacterRange: NSIntersectionRange(run.range, range))
            }
        }
        colored = range
    }
}
