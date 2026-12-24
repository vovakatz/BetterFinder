import AppKit

/// The questions asked before edits in the Preview panel are lost.
@MainActor
enum EditPrompt {
    /// Asks whether to save a file the user has moved on from, and keeps asking
    /// until the edits are saved or given up.
    static func saveBeforeLeaving(_ file: EditedFile, in window: NSWindow?) async {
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

            guard await ConflictPrompt.show(alert, in: window) == .alertFirstButtonReturn else { return }
            do {
                if failure == nil {
                    try file.save()
                } else if let copy = await askForLocation(of: file, in: window) {
                    try file.text.write(to: copy, atomically: true, encoding: .utf8)
                    return
                }
            } catch {
                failure = error.localizedDescription
            }
        }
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
