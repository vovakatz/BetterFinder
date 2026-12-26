import AppKit

/// The questions asked before edits in the Preview panel are lost.
@MainActor
enum EditPrompt {
    private struct OpenFile {
        weak var file: EditedFile?
        weak var window: NSWindow?
    }

    /// Every file in an editor, in all windows.
    private static var openFiles: [OpenFile] = []
    private static var promptsShown = 0

    /// Has `file` asked about when the user quits.
    static func track(_ file: EditedFile, in window: NSWindow?) {
        openFiles.removeAll { $0.file == nil }
        openFiles.append(OpenFile(file: file, window: window))
    }

    static var hasUnsavedEdits: Bool { openFiles.contains { $0.file?.hasChanges == true } }

    /// True while the user is being asked about a file they've left.
    static var isAsking: Bool { promptsShown > 0 }

    /// Asks about every file with unsaved edits. Returns false if the user
    /// decides not to quit. Nothing is given up until they have answered for all.
    static func saveBeforeQuitting() async -> Bool {
        for open in openFiles {
            guard let file = open.file, file.hasChanges else { continue }
            open.window?.makeKeyAndOrderFront(nil)
            guard await saveBeforeLeaving(file, in: open.window, canCancel: true) else { return false }
        }
        return true
    }

    /// Asks whether to save a file the user has moved on from, and keeps asking
    /// until the edits are saved or given up. Returns false if they cancel.
    @discardableResult
    static func saveBeforeLeaving(_ file: EditedFile, in window: NSWindow?, canCancel: Bool = false) async -> Bool {
        promptsShown += 1
        defer { promptsShown -= 1 }
        var failure: String?
        while file.hasChanges {
            let alert = NSAlert()
            alert.alertStyle = .warning
            if let failure {
                alert.messageText = "“\(file.name)” couldn’t be saved."
                alert.informativeText = failure
                alert.addButton(withTitle: "Save As…")
            } else {
                alert.messageText = "Do you want to save the changes you made to “\(file.name)”?"
                alert.informativeText = file.isChangedOnDisk
                    ? "Another program has changed this file too. Saving replaces its changes."
                    : "Your changes will be lost if you don’t save them."
                alert.addButton(withTitle: "Save")
            }
            alert.addButton(withTitle: "Don’t Save").hasDestructiveAction = true
            if canCancel { alert.addButton(withTitle: "Cancel") }

            switch await ConflictPrompt.show(alert, in: window) {
            case .alertFirstButtonReturn: break
            case .alertSecondButtonReturn: return true
            default: return !canCancel
            }
            do {
                if failure == nil {
                    _ = try await save(file, in: window)
                } else if let copy = await askForLocation(of: file, in: window) {
                    let data = file.format.data(for: file.text) ?? Data(file.text.utf8)
                    try data.write(to: copy, options: .atomic)
                    return true
                }
            } catch {
                failure = error.localizedDescription
            }
        }
        return true
    }

    /// Saves the file, and offers UTF-8 if its text encoding doesn't have all
    /// of the characters. Returns false if the user cancels.
    static func save(_ file: EditedFile, in window: NSWindow?) async throws -> Bool {
        do {
            try file.save()
        } catch is EditedFile.EncodingError {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "“\(file.name)” can’t be saved with its text encoding."
            alert.informativeText = "It’s stored as \(String.localizedName(of: file.format.encoding)), which doesn’t have all of the characters you typed. "
                + "UTF-8 has them, but some older programs can’t read it."
            alert.addButton(withTitle: "Save as UTF-8")
            alert.addButton(withTitle: "Cancel")
            guard await ConflictPrompt.show(alert, in: window) == .alertFirstButtonReturn else { return false }
            try file.save(as: .utf8)
        }
        return true
    }

    /// Returns true to keep the user's version, false to load the one on disk.
    static func keepEdits(to file: EditedFile, in window: NSWindow?) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Another program has changed “\(file.name)”."
        alert.informativeText = "You have unsaved changes to it. If you keep them, saving replaces the other program’s changes."
        alert.addButton(withTitle: "Keep My Changes")
        alert.addButton(withTitle: "Discard and Reload").hasDestructiveAction = true
        return await ConflictPrompt.show(alert, in: window) == .alertFirstButtonReturn
    }

    private static func askForLocation(of file: EditedFile, in window: NSWindow?) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        let response = if let window, window.isVisible {
            await panel.beginSheetModal(for: window)
        } else {
            panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }
}
