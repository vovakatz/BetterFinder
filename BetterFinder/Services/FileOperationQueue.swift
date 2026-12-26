import Foundation

/// A copy, move or delete request, either waiting in a `FileOperationQueue` or running.
struct QueuedFileOperation: Identifiable {
    let id = UUID()
    let sources: [URL]
    /// Nil for operations that remove items.
    let destination: URL?
    let operation: FileOperationProgress.Operation
    /// Does the work, in the background.
    let run: @Sendable (
        _ isCancelled: @escaping @Sendable () -> Bool,
        _ progress: @escaping @Sendable (FileOperationProgress) -> Void
    ) -> FileOperationResult
    /// Called on the main actor once the operation has run, including after a
    /// cancel. Not called for an operation removed from the queue before it started.
    let onFinish: (FileOperationResult) -> Void
    /// What this does, undoes or redoes, if that can be undone.
    var change: FileChange?
    /// Called if the user removes the operation from the queue before it started.
    var onRemoved: () -> Void = {}

    /// "“Vacation 2025”" for a single item, "3 items" otherwise.
    private var itemsPhrase: String {
        if sources.count == 1, let only = sources.first {
            return "“\(only.lastPathComponent)”"
        }
        return "\(sources.count) items"
    }

    /// "Copy 3 items to “Archive”"
    var pendingTitle: String { title(verb: operation.imperative) }

    /// "Copying 3 items to “Archive”"
    var runningTitle: String { title(verb: operation.presentParticiple) }

    /// "copying 3 items to “Archive”", for the middle of a sentence.
    var runningPhrase: String { runningTitle.prefix(1).lowercased() + runningTitle.dropFirst() }

    private func title(verb: String) -> String {
        switch operation {
        case .copy, .move:
            return "\(verb) \(itemsPhrase) to “\(destination?.lastPathComponent ?? "")”"
        case .trash, .emptyTrash:
            return "\(verb): \(itemsPhrase)"
        case .delete:
            return "\(verb) \(itemsPhrase)"
        }
    }

    /// The folder the sources came from, when they all share one.
    var sourceFolderName: String? {
        let parents = Set(sources.map { $0.deletingLastPathComponent().standardizedFileURL })
        guard parents.count == 1, let parent = parents.first else { return nil }
        return parent.lastPathComponent
    }
}

/// Runs one window's copy, move and delete operations one at a time, in the order
/// they were requested, on a background task.
@Observable
final class FileOperationQueue {
    private(set) var current: QueuedFileOperation?
    /// Nil until the operation has run long enough to be worth showing.
    private(set) var progress: FileOperationProgress?
    private(set) var pending: [QueuedFileOperation] = []

    /// Every queue with an operation running, in all windows. Being listed also
    /// keeps a queue alive, so it finishes even if its window is closed.
    private(set) static var busy: [FileOperationQueue] = []

    @ObservationIgnored private let service = FileOperationService()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var latestProgress: FileOperationProgress?

    func enqueue(
        items: [TransferItem],
        destination: URL,
        operation: FileOperationProgress.Operation,
        change: FileChange? = nil,
        onRemoved: @escaping () -> Void = {},
        onFinish: @escaping (FileOperationResult) -> Void
    ) {
        guard !items.isEmpty else { return }
        let service = service
        pending.append(QueuedFileOperation(
            sources: items.map(\.source),
            destination: destination,
            operation: operation,
            run: {
                let result = service.execute(items: items, operation: operation, isCancelled: $0, progress: $1)
                change?.add(items.filter { result.completedSources.contains($0.source) }.map { ($0.source, $0.destination) })
                return result
            },
            onFinish: onFinish,
            change: change,
            onRemoved: onRemoved
        ))
        startNextIfIdle()
    }

    /// Moves items to the Trash or deletes them, depending on `operation`.
    func enqueueRemoval(
        of urls: [URL],
        operation: FileOperationProgress.Operation,
        unlocking: Bool = false,
        change: FileChange? = nil,
        onRemoved: @escaping () -> Void = {},
        onFinish: @escaping (FileOperationResult) -> Void
    ) {
        guard !urls.isEmpty else { return }
        let service = service
        pending.append(QueuedFileOperation(
            sources: urls,
            destination: nil,
            operation: operation,
            run: {
                let result = service.remove(urls, operation: operation, unlocking: unlocking, isCancelled: $0, progress: $1)
                change?.add(result.trashed.map { ($0.key, $0.value) })
                return result
            },
            onFinish: onFinish,
            change: change,
            onRemoved: onRemoved
        ))
        startNextIfIdle()
    }

    /// Undoes or redoes a change. If it's still being made, that stops first.
    func enqueue(_ change: FileChange, undoing: Bool, onFinish: @escaping (FileOperationResult) -> Void) {
        pending.removeAll { $0.change === change }
        if current?.change === change { cancelCurrent() }

        let items = change.items(toUndo: undoing)
        pending.append(QueuedFileOperation(
            sources: items.map(\.current),
            destination: items.first?.target.deletingLastPathComponent(),
            operation: change.kind == .trash && !undoing ? .trash : .move,
            run: { change.perform(undoing: undoing, isCancelled: $0, progress: $1) },
            onFinish: onFinish,
            change: change
        ))
        startNextIfIdle()
    }

    /// Cancels the running operation. The next queued one starts once the
    /// cancelled one has stopped and cleaned up.
    func cancelCurrent() {
        task?.cancel()
    }

    /// Drops what's waiting, cancels the running operation and returns once it
    /// has stopped and cleaned up.
    func stop() async {
        pending.removeAll()
        task?.cancel()
        await task?.value
    }

    func removePending(id: QueuedFileOperation.ID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending.remove(at: index).onRemoved()
    }

    private func startNextIfIdle() {
        guard current == nil, !pending.isEmpty else { return }

        let next = pending.removeFirst()
        current = next
        if !Self.busy.contains(where: { $0 === self }) { Self.busy.append(self) }
        latestProgress = FileOperationProgress(
            operation: next.operation,
            completedUnitCount: 0,
            totalUnitCount: 0,
            currentItemName: nil,
            statusMessage: "Preparing..."
        )

        let id = next.id
        let run = next.run

        // Most operations are over in a moment, and showing progress for those
        // would make the toolbar flicker.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.current?.id == id else { return }
            self.progress = self.latestProgress
        }

        task = Task.detached(priority: .utility) { [weak self] in
            let result = run({ Task.isCancelled }) { progress in
                DispatchQueue.main.async {
                    // A tick can land after `finish` has moved on to the next operation.
                    guard let self, self.current?.id == id else { return }
                    self.latestProgress = progress
                    if self.progress != nil { self.progress = progress }
                }
            }

            await self?.finish(id: id, result: result)
        }
    }

    private func finish(id: QueuedFileOperation.ID, result: FileOperationResult) {
        guard let finished = current, finished.id == id else { return }
        current = nil
        progress = nil
        latestProgress = nil
        task = nil
        finished.onFinish(result)
        startNextIfIdle()
        if current == nil { Self.busy.removeAll { $0 === self } }
    }
}
