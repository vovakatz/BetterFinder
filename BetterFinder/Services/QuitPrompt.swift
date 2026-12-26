import AppKit

/// Makes sure that quitting doesn't lose edits or cut a copy short.
@MainActor
enum QuitPrompt {
    private static var isAskingAboutFiles = false

    static var isNeeded: Bool { !FileOperationQueue.busy.isEmpty || EditPrompt.hasUnsavedEdits }

    /// True while a question is open that has to be answered first.
    static var isAsking: Bool { isAskingAboutFiles || EditPrompt.isAsking }

    /// Asks about running operations and unsaved edits, then stops the
    /// operations and waits for them to clean up. Returns false if the user
    /// decides not to quit. Nothing is stopped until they have answered for all.
    static func prepareToQuit() async -> Bool {
        if !FileOperationQueue.busy.isEmpty {
            guard await confirmStopping() else { return false }
        }
        guard await EditPrompt.saveBeforeQuitting() else { return false }

        while let queue = FileOperationQueue.busy.first { await queue.stop() }
        // Stopping can fail to put a replaced item back, and only the alert says where it is.
        await ConflictPrompt.waitForErrors()
        return true
    }

    private static func confirmStopping() async -> Bool {
        isAskingAboutFiles = true
        defer { isAskingAboutFiles = false }

        let running = FileOperationQueue.busy.compactMap(\.current)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = running.count == 1
            ? "BetterFinder is still \(running[0].runningPhrase)."
            : "BetterFinder is still working on your files."
        alert.informativeText = "If you quit now, it stops before it’s finished. "
            + "Items that are only partly copied are removed, and items being replaced are put back."
        alert.addButton(withTitle: "Don’t Quit")
        alert.addButton(withTitle: "Stop and Quit").hasDestructiveAction = true

        // A window that already shows a sheet couldn't show this one until that's closed.
        let window = NSApp?.mainWindow
        let answer = await ConflictPrompt.show(alert, in: window?.attachedSheet == nil ? window : nil)
        return answer == .alertSecondButtonReturn
    }
}
