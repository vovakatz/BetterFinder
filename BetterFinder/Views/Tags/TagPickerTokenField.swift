import SwiftUI
import AppKit

/// SwiftUI wrapper around `NSTokenField` that displays each token as a
/// colored dot + name, with autocomplete sourced from the current tag
/// catalog. Editing commits the new tag list via the `onCommit` closure.
struct TagPickerTokenField: NSViewRepresentable {
    /// The current tag list. A different one resets the field.
    let tags: [FileTag]

    /// Available tags for autocomplete.
    let availableTags: [FileTag]

    /// Called with the new tag list once a tag is finished or removed, but not
    /// while one is being typed.
    var onCommit: ([FileTag]) -> Void = { _ in }

    func makeNSView(context: Context) -> NSTokenField {
        let field = AppendingTokenField()
        field.tokenStyle = .rounded
        field.delegate = context.coordinator
        field.completionDelay = 0.1
        field.font = .systemFont(ofSize: 11)
        field.cell?.usesSingleLineMode = false
        field.cell?.wraps = true
        field.objectValue = tags.map(\.name)
        context.coordinator.shownNames = tags.map(\.name)
        return field
    }

    func updateNSView(_ field: NSTokenField, context: Context) {
        context.coordinator.parent = self
        // Compared with what was last set, not with the field, which may also
        // hold text that's still being typed.
        let names = tags.map(\.name)
        if context.coordinator.shownNames != names {
            context.coordinator.shownNames = names
            field.objectValue = names
            (field as? AppendingTokenField)?.moveCursorToEnd()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, NSTokenFieldDelegate {
        var parent: TagPickerTokenField
        var shownNames: [String] = []

        init(parent: TagPickerTokenField) {
            self.parent = parent
        }

        // Autocomplete from the catalog.
        func tokenField(
            _ tokenField: NSTokenField,
            completionsForSubstring substring: String,
            indexOfToken tokenIndex: Int,
            indexOfSelectedItem selectedIndex: UnsafeMutablePointer<Int>?
        ) -> [Any]? {
            let matches = parent.availableTags
                .map(\.name)
                .filter { $0.localizedCaseInsensitiveContains(substring) }
            return matches
        }

        // Commit when a token is added or removed. Finished tokens are
        // attachments in the editor, so any other text is still being typed.
        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTokenField else { return }
            let isTyping = field.currentEditor()?.string.contains { $0 != "\u{fffc}" } ?? false
            if !isTyping { commit(field) }
        }

        // Commit on blur and Return.
        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTokenField else { return }
            commit(field)
        }

        private func commit(_ field: NSTokenField) {
            var seen: Set<String> = []
            let names = ((field.objectValue as? [String]) ?? []).filter { seen.insert($0).inserted }
            guard names != shownNames else { return }
            shownNames = names
            let resolved = names.map { name -> FileTag in
                if let known = parent.availableTags.first(where: { $0.name == name }) {
                    return known
                }
                return FileTag(name: name, color: .none)
            }
            parent.onCommit(resolved)
        }
    }
}

/// Keeps the cursor at the end when it gets focus or new tags. A text field
/// normally selects everything, and then typing a new tag would replace the others.
private final class AppendingTokenField: NSTokenField {
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        moveCursorToEnd()
        return accepted
    }

    /// Does nothing unless the field is being edited.
    func moveCursorToEnd() {
        guard let editor = currentEditor() else { return }
        editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
    }
}
