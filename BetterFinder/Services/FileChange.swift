import Foundation

/// Items that the user moved, renamed or put in the Trash, for Undo and Redo.
///
/// Only read and changed as part of a window's `FileOperationQueue`, or while
/// that isn't working on it. So each operation sees what the one before it did.
nonisolated final class FileChange: @unchecked Sendable {
    enum Kind: String {
        case move = "Move"
        case rename = "Rename"
        case trash = "Move to Trash"
    }

    private struct Step {
        let original: URL
        /// In the Trash, the name can be different each time.
        var changed: URL
        /// The item itself, so that nothing else with its name is touched.
        var item: FileIdentity?
        var isUndone = false

        var current: URL { isUndone ? original : changed }
        var target: URL { isUndone ? changed : original }
    }

    let kind: Kind
    private let lock = NSLock()
    private var steps: [Step] = []

    init(_ kind: Kind) {
        self.kind = kind
    }

    /// Notes what has been done.
    func add(_ items: [(original: URL, changed: URL)]) {
        let new = items.map { Step(original: $0.original, changed: $0.changed, item: FileIdentity(of: $0.changed)) }
        lock.withLock { steps += new }
    }

    /// Where items that can be undone are now, and where they would go. The
    /// other way around for redoing.
    func items(toUndo: Bool) -> [(current: URL, target: URL)] {
        lock.withLock { steps.filter { $0.isUndone != toUndo }.map { ($0.current, $0.target) } }
    }

    /// Undoes or redoes the change, as far as that's possible.
    func perform(
        undoing: Bool,
        isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (FileOperationProgress) -> Void
    ) -> FileOperationResult {
        let service = FileOperationService()
        let steps = lock.withLock { self.steps }
        var errors: [String] = []
        var toMove: [Int] = []
        // Where each item ended up.
        var moved: [Int: URL] = [:]

        for (index, step) in steps.enumerated() where step.isUndone != undoing {
            guard let item = FileIdentity(of: step.current), item == step.item else {
                let folder = FileManager.default.displayName(atPath: step.current.deletingLastPathComponent().path)
                errors.append("“\(step.current.lastPathComponent)” isn’t in “\(folder)” anymore.")
                continue
            }
            if kind == .rename, FileIdentity(of: step.target) == item, isSameNameInOtherCase(step) {
                // To the file service, the new name would look taken.
                do {
                    try FileManager.default.moveItem(at: step.current, to: step.target)
                    moved[index] = step.target
                } catch {
                    errors.append(error.localizedDescription)
                }
                continue
            }
            toMove.append(index)
        }

        let sources = toMove.map { steps[$0].current }
        var needsPermission: [URL] = []
        var locked: [URL] = []
        if kind == .trash, !undoing {
            let result = service.remove(sources, operation: .trash, isCancelled: isCancelled, progress: progress)
            for index in toMove { moved[index] = result.trashed[steps[index].current] }
            errors += result.errors
            needsPermission = result.needsPermission
            locked = result.locked
        } else {
            let items = toMove.map { TransferItem(source: steps[$0].current, destination: steps[$0].target, replacing: nil) }
            let result = service.execute(items: items, operation: .move, isCancelled: isCancelled, progress: progress)
            for index in toMove where result.completedSources.contains(steps[index].current) { moved[index] = steps[index].target }
            errors += result.errors
        }

        lock.withLock {
            for (index, url) in moved {
                if !undoing { self.steps[index].changed = url }
                self.steps[index].isUndone = undoing
                self.steps[index].item = FileIdentity(of: url)
            }
        }
        return FileOperationResult(
            completedSources: Set(moved.keys.map { steps[$0].current }), errors: errors, needsPermission: needsPermission, locked: locked
        )
    }

    /// A hard link would have the same identity too.
    private func isSameNameInOtherCase(_ step: Step) -> Bool {
        step.current.lastPathComponent.compare(step.target.lastPathComponent, options: .caseInsensitive) == .orderedSame
    }
}
