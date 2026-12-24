import AppKit

/// Moves items to the Trash or deletes them in the background, then asks about
/// any that need an administrator.
@MainActor
enum ItemDeleter {
    /// `onRemoved` is called once the queued work is done, and again after each
    /// item removed as an administrator.
    static func remove(
        _ urls: [URL],
        operation: FileOperationProgress.Operation,
        queue: FileOperationQueue,
        window: @escaping () -> NSWindow?,
        onRemoved: @escaping (Set<URL>) -> Void
    ) {
        queue.enqueueRemoval(of: urls, operation: operation) { result in
            onRemoved(result.completedSources)
            Task {
                var errors = result.errors
                for (index, url) in result.needsPermission.enumerated() {
                    let remaining = result.needsPermission.count - index
                    let answer = await askAboutPermission(url, operation: operation, remaining: remaining, in: window())
                    if answer == .stop { break }
                    guard answer == .authenticate else { continue }
                    switch await removeAsAdministrator(url, operation: operation) {
                    case .removed: onRemoved([url])
                    case .cancelled: break
                    case .failed(let message): errors.append(message)
                    }
                }
                if !errors.isEmpty { ConflictPrompt.showErrors(errors, in: window()) }
            }
        }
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
        case removed
        case cancelled
        case failed(String)
    }

    private static func removeAsAdministrator(
        _ url: URL,
        operation: FileOperationProgress.Operation
    ) async -> AdministratorResult {
        let command: String
        if operation == .trash {
            let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
            command = "mv \(shellQuote(url.path)) \(shellQuote(uniqueDestination(for: url, in: trash).path))"
        } else {
            command = "rm -rf \(shellQuote(url.path))"
        }

        // osascript, because NSAppleScript only works on the main thread and
        // would freeze the app until the password is entered.
        let result = await ProcessRunner.run("/usr/bin/osascript", arguments: [
            "-e",
            "do shell script \(appleScriptQuote(command)) with prompt \"BetterFinder wants to remove an item.\" with administrator privileges",
        ])
        if result.exitCode == 0 { return .removed }
        if result.stderr.contains("(-128)") { return .cancelled }
        let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed("“\(url.lastPathComponent)” couldn’t be removed. \(reason)")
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
