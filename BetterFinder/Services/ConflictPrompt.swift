import AppKit

/// The alerts shown for name conflicts and for file actions that failed.
@MainActor
enum ConflictPrompt {
    /// Returns nil if the user cancels.
    static func ask(
        _ conflict: TransferConflict,
        operation: FileOperationProgress.Operation,
        in window: NSWindow?
    ) async -> ConflictAnswer? {
        let alert = NSAlert()
        let folderName = conflict.destination.deletingLastPathComponent().lastPathComponent
        alert.messageText = "“\(conflict.destination.lastPathComponent)” already exists in “\(folderName)”."

        if conflict.canReplace {
            let verb = operation.presentParticiple.lowercased()
            var text = "Do you want to replace it with the one you’re \(verb)?"
            if conflict.existingIsFolder {
                text += " Replacing the folder removes everything in it, including items that aren’t in the new one."
            }
            alert.informativeText = text
        } else {
            alert.informativeText = "This item can’t be replaced, but you can keep both."
        }

        // Return keeps both, so pressing it by reflex can't delete anything.
        var responses: [ConflictChoice?] = []
        if conflict.canReplace {
            let replace = alert.addButton(withTitle: "Replace")
            replace.hasDestructiveAction = true
            replace.keyEquivalent = ""
            responses.append(.replace)
        }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        responses.append(nil)
        alert.addButton(withTitle: "Keep Both").keyEquivalent = "\r"
        responses.append(.keepBoth)

        if conflict.remaining > 1 {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Apply to All"
        }

        let response = await show(alert, in: window)
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard responses.indices.contains(index), let choice = responses[index] else { return nil }
        return ConflictAnswer(choice: choice, applyToAll: alert.suppressionButton?.state == .on)
    }

    static func showErrors(_ errors: [String], title: String? = nil, in window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title ?? (errors.count == 1
            ? "There was a problem with 1 item."
            : "There were problems with \(errors.count) items.")
        let shown = 5
        var lines = Array(errors.prefix(shown))
        if errors.count > shown { lines.append("…and \(errors.count - shown) more.") }
        alert.informativeText = lines.joined(separator: "\n")
        let id = UUID()
        openErrors[id] = Task {
            _ = await show(alert, in: window)
            openErrors[id] = nil
        }
    }

    private static var openErrors: [UUID: Task<Void, Never>] = [:]

    /// Returns once the user has closed every alert from `showErrors`.
    static func waitForErrors() async {
        while let next = openErrors.values.first { await next.value }
    }

    /// Set only by tests, which have nobody to answer an alert.
    static var answer: ((NSAlert) -> NSApplication.ModalResponse)?

    static func show(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        if let answer { return answer(alert) }
        guard let window, window.isVisible else { return alert.runModal() }
        return await alert.beginSheetModal(for: window)
    }
}
