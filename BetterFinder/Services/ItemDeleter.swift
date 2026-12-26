import AppKit

/// Moves items to the Trash or deletes them in the background, then asks about
/// any that are locked or need an administrator.
@MainActor
enum ItemDeleter {
    /// `onRemoved` is called once the queued work is done, and again after
    /// removing locked items, and each item that took an administrator.
    /// `onEnd` is called when nothing more will be removed. What was moved to
    /// the Trash is noted in `change`.
    static func remove(
        _ urls: [URL],
        operation: FileOperationProgress.Operation,
        unlocking: Bool = false,
        change: FileChange? = nil,
        queue: FileOperationQueue,
        window: @escaping () -> NSWindow?,
        onEnd: @escaping () -> Void = {},
        onRemoved: @escaping (Set<URL>) -> Void
    ) {
        queue.enqueueRemoval(of: urls, operation: operation, unlocking: unlocking, change: change, onRemoved: onEnd) { result in
            onRemoved(result.completedSources)
            Task {
                var removesLocked = false
                if !result.locked.isEmpty {
                    removesLocked = await askAboutLocked(result.locked, operation: operation, in: window())
                }
                defer { if !removesLocked { onEnd() } }
                if removesLocked {
                    remove(result.locked, operation: operation, unlocking: true, change: change, queue: queue, window: window, onEnd: onEnd, onRemoved: onRemoved)
                }
                var errors = result.errors
                for (index, url) in result.needsPermission.enumerated() {
                    let remaining = result.needsPermission.count - index
                    let answer = await askAboutPermission(url, operation: operation, remaining: remaining, in: window())
                    if answer == .stop { break }
                    guard answer == .authenticate else { continue }
                    switch await removeAsAdministrator(url, operation: operation) {
                    case .removed(let newURL):
                        if let newURL { change?.add([(url, newURL)]) }
                        onRemoved([url])
                    case .cancelled: break
                    case .failed(let message): errors.append(message)
                    }
                }
                if !errors.isEmpty { ConflictPrompt.showErrors(errors, in: window()) }
            }
        }
    }

    // MARK: - Locked items

    private static func askAboutLocked(_ urls: [URL], operation: FileOperationProgress.Operation, in window: NSWindow?) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if urls.count == 1 {
            let name = urls[0].lastPathComponent
            alert.messageText = FileLock.isLocked(urls[0]) ? "“\(name)” is locked." : "“\(name)” contains locked items."
        } else {
            alert.messageText = "\(urls.count) of the items are locked."
        }
        let them = urls.count == 1 ? "it" : "them"
        let remove: NSButton
        if operation == .trash {
            alert.informativeText = "Do you want to move \(them) to the Trash anyway?"
            remove = alert.addButton(withTitle: "Move to Trash")
        } else {
            alert.informativeText = "Do you want to delete \(them) anyway?"
            remove = alert.addButton(withTitle: "Delete")
            remove.hasDestructiveAction = true
            // So pressing Return by reflex can't delete anything.
            remove.keyEquivalent = ""
        }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return await ConflictPrompt.show(alert, in: window) == .alertFirstButtonReturn
    }

    // MARK: - Permission prompt

    private enum PermissionAnswer {
        case authenticate, skip, stop
    }

    private static func askAboutPermission(
        _ url: URL,
        operation: FileOperationProgress.Operation,
        remaining: Int,
        in window: NSWindow?
    ) async -> PermissionAnswer {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = operation == .trash
            ? "You don’t have permission to move “\(url.lastPathComponent)” to the Trash."
            : "You don’t have permission to delete “\(url.lastPathComponent)”."
        alert.informativeText = "You can try again as an administrator."

        var answers: [PermissionAnswer] = [.authenticate, .skip]
        alert.addButton(withTitle: "Authenticate")
        alert.addButton(withTitle: "Skip").keyEquivalent = remaining > 1 ? "" : "\u{1b}"
        if remaining > 1 {
            alert.informativeText += " \(remaining - 1) more can’t be removed either."
            alert.addButton(withTitle: "Stop").keyEquivalent = "\u{1b}"
            answers.append(.stop)
        }

        let response = await ConflictPrompt.show(alert, in: window)
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return answers.indices.contains(index) ? answers[index] : .stop
    }

    // MARK: - Administrator

    private enum AdministratorResult {
        /// To this place, if it wasn't deleted.
        case removed(URL?)
        case cancelled
        case failed(String)
    }

    private static func removeAsAdministrator(
        _ url: URL,
        operation: FileOperationProgress.Operation
    ) async -> AdministratorResult {
        var destination: URL?
        if operation == .trash {
            let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
            destination = uniqueDestination(for: url, in: trash)
        }
        let command = administratorCommand(for: url, movingTo: destination)

        // osascript, because NSAppleScript only works on the main thread and
        // would freeze the app until the password is entered.
        let result = await ProcessRunner.run("/usr/bin/osascript", arguments: [
            "-e",
            "do shell script \(appleScriptQuote(command)) with prompt \"BetterFinder wants to remove an item.\" with administrator privileges",
        ])
        if result.exitCode == 0 { return .removed(destination) }
        if result.stderr.contains("(-128)") { return .cancelled }
        let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed("“\(url.lastPathComponent)” couldn’t be removed. \(reason)")
    }

    /// A shell command that deletes an item, or moves it to `destination`.
    static func administratorCommand(for url: URL, movingTo destination: URL?) -> String {
        guard let destination else { return "rm -rf \(shellQuote(url.path))" }
        let move = "mv \(shellQuote(url.path)) \(shellQuote(destination.path))"
        // Unlike `rm`, `mv` can't move a locked item, not even for an administrator.
        return FileLock.isLocked(url) ? "chflags -h nouchg,nouappnd \(shellQuote(url.path)) && \(move)" : move
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptQuote(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func uniqueDestination(for url: URL, in folder: URL) -> URL {
        let name = url.lastPathComponent as NSString
        var destination = folder.appendingPathComponent(url.lastPathComponent)
        var counter = 1
        while destination.itemExists {
            let stem = "\(name.deletingPathExtension) \(counter)"
            destination = folder.appendingPathComponent(name.pathExtension.isEmpty ? stem : "\(stem).\(name.pathExtension)")
            counter += 1
        }
        return destination
    }
}
