import Foundation

struct FileOperationProgress: Sendable {
    nonisolated enum Operation: Sendable {
        case copy
        case move
        case trash
        case delete
        case emptyTrash

        nonisolated var infinitive: String {
            switch self {
            case .copy:
                return "copy"
            case .move:
                return "move"
            case .trash:
                return "move to the Trash"
            case .delete:
                return "delete"
            case .emptyTrash:
                return "emptying the Trash"
            }
        }

        nonisolated var imperative: String {
            switch self {
            case .copy:
                return "Copy"
            case .move:
                return "Move"
            case .trash:
                return "Move to Trash"
            case .delete:
                return "Delete"
            case .emptyTrash:
                return "Empty Trash"
            }
        }

        nonisolated var presentParticiple: String {
            switch self {
            case .copy:
                return "Copying"
            case .move:
                return "Moving"
            case .trash:
                return "Moving to Trash"
            case .delete:
                return "Deleting"
            case .emptyTrash:
                return "Emptying Trash"
            }
        }
    }

    let operation: Operation
    let completedUnitCount: Int
    let totalUnitCount: Int
    let currentItemName: String?
    let statusMessage: String?

    var fractionCompleted: Double? {
        guard totalUnitCount > 0 else { return nil }
        let progress = Double(completedUnitCount) / Double(totalUnitCount)
        return min(1, max(0, progress))
    }

    var title: String {
        guard totalUnitCount > 0 else {
            return "\(operation.presentParticiple)..."
        }

        let completed = min(completedUnitCount, totalUnitCount)
        let noun = totalUnitCount == 1 ? "item" : "items"
        return "\(operation.presentParticiple) \(completed) of \(totalUnitCount) \(noun)"
    }

    var detail: String? {
        if let statusMessage, !statusMessage.isEmpty {
            return statusMessage
        }
        if let currentItemName, !currentItemName.isEmpty {
            return currentItemName
        }
        return nil
    }
}

struct FileOperationResult: Sendable {
    let completedSources: Set<URL>
    let errors: [String]
    /// Items that couldn't be removed without an administrator.
    var needsPermission: [URL] = []

    var allSucceeded: Bool {
        errors.isEmpty && needsPermission.isEmpty
    }
}

struct FileOperationService: Sendable {
    private nonisolated enum PlannedNodeKind {
        case directory
        case item
    }

    private struct PlannedNode {
        let source: URL
        let destination: URL
        let kind: PlannedNodeKind
    }

    private struct CopiedNode {
        let source: URL
        let kind: PlannedNodeKind
        let version: FileVersion
    }

    private struct RootPlan: Sendable {
        let source: URL
        let destination: URL
        let replacing: FileIdentity?
        let nodes: [PlannedNode]
        let usesDirectMove: Bool
        let requiresCleanup: Bool
        let progressUnitCount: Int
    }

    private enum FileOperationError: LocalizedError {
        case destinationInsideSource
        case destinationExists(String)
        case replacesSource(String)
        case leftoverOldItem(hiddenName: String)
        case oldItemNotRestored(hiddenName: String, reason: String)
        case nameHasSlash
        case reservedName(String)
        case changedDuringMove(names: [String])

        var errorDescription: String? {
            switch self {
            case .nameHasSlash:
                return "A name can’t contain a slash (/)."
            case .reservedName(let name):
                return "“\(name)” is reserved by the system."
            case .destinationInsideSource:
                return "You can't copy or move a folder into itself."
            case .destinationExists(let name):
                return "An item named “\(name)” already exists in the destination."
            case .replacesSource(let name):
                return "“\(name)” can't be replaced, because it is or contains the item being transferred."
            case .changedDuringMove(let names):
                let shown = names.prefix(3).map { "“\($0)”" }.joined(separator: ", ")
                let more = names.count > 3 ? " and \(names.count - 3) more" : ""
                return "It was copied, but these were added or changed during the move, so they were kept in the original place: \(shown)\(more)."
            case .leftoverOldItem(let hiddenName):
                return "The new item is in place, but the old one couldn't be deleted. It is hidden in the same folder as “\(hiddenName)”."
            case .oldItemNotRestored(let hiddenName, let reason):
                return "\(reason) The item being replaced couldn't be put back. It is hidden in the same folder as “\(hiddenName)”."
            }
        }
    }

    /// Throws if a name typed by the user would lead to another folder.
    nonisolated static func checkName(_ name: String) throws {
        if name.contains("/") { throw FileOperationError.nameHasSlash }
        if name == "." || name == ".." { throw FileOperationError.reservedName(name) }
    }

    /// Creates an empty file, or throws if anything already has that name.
    nonisolated func createEmptyFile(at url: URL) throws {
        try Data().write(to: url, options: .withoutOverwriting)
    }

    nonisolated func execute(
        items: [TransferItem],
        operation: FileOperationProgress.Operation,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: @escaping @Sendable (FileOperationProgress) -> Void
    ) -> FileOperationResult {
        let fileManager = FileManager.default
        var completedSources: Set<URL> = []
        var errors: [String] = []
        var plans: [RootPlan] = []

        for item in items {
            do {
                plans.append(try makePlan(for: item, operation: operation))
            } catch {
                errors.append(errorMessage(for: operation, source: item.source, error: error))
            }
        }

        let totalUnitCount = plans.reduce(0) { $0 + $1.progressUnitCount }
        var completedUnitCount = 0

        progress(FileOperationProgress(
            operation: operation,
            completedUnitCount: completedUnitCount,
            totalUnitCount: totalUnitCount,
            currentItemName: nil,
            statusMessage: "Preparing..."
        ))

        func report(_ currentItemName: String?, status: String? = nil) {
            progress(FileOperationProgress(
                operation: operation,
                completedUnitCount: completedUnitCount,
                totalUnitCount: totalUnitCount,
                currentItemName: currentItemName,
                statusMessage: status
            ))
        }

        for plan in plans {
            if isCancelled() { break }

            // Undoing a failed transfer deletes `plan.destination`, so it must
            // only run while that path holds nothing but a partial copy.
            var canUndo = false
            var oldItem: URL?
            // What was copied, for deleting the originals of a move.
            var copied: [CopiedNode] = []

            do {
                if let existing = FileIdentity(of: plan.destination) {
                    // Something else may have taken the name while this waited in the queue.
                    guard existing == plan.replacing else {
                        throw FileOperationError.destinationExists(plan.destination.lastPathComponent)
                    }
                    guard !FileIdentity.withAncestors(of: [plan.source]).contains(existing) else {
                        throw FileOperationError.replacesSource(plan.destination.lastPathComponent)
                    }
                    oldItem = try setAside(plan.destination, fileManager: fileManager)
                }
                canUndo = true

                if plan.usesDirectMove {
                    try fileManager.moveItem(at: plan.source, to: plan.destination)
                    canUndo = false
                    completedUnitCount += plan.progressUnitCount
                    report(plan.source.lastPathComponent)
                } else {
                    for node in plan.nodes {
                        if isCancelled() { throw CancellationError() }
                        // Read first, so a change during the copy is noticed.
                        if plan.requiresCleanup, let version = FileVersion(of: node.source) {
                            copied.append(CopiedNode(source: node.source, kind: node.kind, version: version))
                        }

                        switch node.kind {
                        case .directory:
                            // Private until it gets the original's permissions below.
                            try fileManager.createDirectory(
                                at: node.destination, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700]
                            )
                        case .item:
                            let parentDirectory = node.destination.deletingLastPathComponent()
                            try fileManager.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
                            try fileManager.copyItem(at: node.source, to: node.destination)
                        }

                        completedUnitCount += 1
                        report(node.source.lastPathComponent)
                    }
                    // After the contents, which may not be allowed into a
                    // read-only folder and would change its date. Deepest first.
                    for node in plan.nodes.reversed() where node.kind == .directory {
                        copyFolderMetadata(from: node.source, to: node.destination, fileManager: fileManager)
                    }
                    // The copy is complete. Deleting the original can fail
                    // partway, so from here on the copy must be kept.
                    canUndo = false
                }
            } catch {
                var failure: Error? = error is CancellationError ? nil : error
                var isOldItemHidden = false
                if canUndo {
                    do {
                        try undo(plan, restoring: oldItem, fileManager: fileManager)
                    } catch {
                        failure = FileOperationError.oldItemNotRestored(
                            hiddenName: oldItem?.lastPathComponent ?? plan.destination.lastPathComponent,
                            reason: failure?.localizedDescription ?? "The operation was cancelled."
                        )
                        isOldItemHidden = true
                    }
                }
                if let failure {
                    let message = errorMessage(for: operation, source: plan.source, error: failure)
                    errors.insert(message, at: isOldItemHidden ? 0 : errors.count)
                }
                continue
            }

            if let oldItem {
                do {
                    try fileManager.removeItem(at: oldItem)
                } catch {
                    // First, so a long list of errors can't push out the hidden name.
                    errors.insert(errorMessage(
                        for: operation,
                        source: plan.source,
                        error: FileOperationError.leftoverOldItem(hiddenName: oldItem.lastPathComponent)
                    ), at: 0)
                }
            }

            if plan.requiresCleanup {
                report(nil, status: "Cleaning up originals...")
                let problems = removeOriginals(copied, fileManager: fileManager)
                guard problems.isEmpty else {
                    errors += problems.map { errorMessage(for: operation, source: plan.source, error: $0) }
                    continue
                }
                completedUnitCount += 1
                report(plan.source.lastPathComponent)
            }

            completedSources.insert(plan.source)
        }

        return FileOperationResult(completedSources: completedSources, errors: errors)
    }

    /// Moves items to the Trash, or deletes them for the other operations.
    /// Carries on past items that can't be removed.
    nonisolated func remove(
        _ urls: [URL],
        operation: FileOperationProgress.Operation,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in }
    ) -> FileOperationResult {
        var completed: Set<URL> = []
        var errors: [String] = []
        var needsPermission: [URL] = []
        var finishedCount = 0
        var lastReport = Date.distantPast

        func report(_ name: String) {
            // Small files go far faster than the progress can be drawn.
            guard Date.now.timeIntervalSince(lastReport) > 0.05 else { return }
            lastReport = .now
            progress(FileOperationProgress(
                operation: operation,
                completedUnitCount: finishedCount,
                // One folder can hold anything, so "0 of 1" would say nothing.
                totalUnitCount: urls.count > 1 ? urls.count : 0,
                currentItemName: name,
                statusMessage: nil
            ))
        }

        let watcher = RemovalWatcher { url in
            report(url.lastPathComponent)
            return !isCancelled()
        }
        let fileManager = FileManager()
        fileManager.delegate = watcher

        withExtendedLifetime(watcher) {
            for url in urls {
                if isCancelled() { break }
                report(url.lastPathComponent)
                do {
                    if operation == .trash {
                        try fileManager.trashItem(at: url, resultingItemURL: nil)
                    } else {
                        try fileManager.removeItem(at: url)
                    }
                    // A cancel partway through a folder can end without an error.
                    if operation == .trash || !url.itemExists { completed.insert(url) }
                } catch {
                    if isCancelled() { break }
                    if isPermissionError(error) {
                        needsPermission.append(url)
                    } else {
                        errors.append(error.localizedDescription)
                    }
                }
                finishedCount += 1
            }
        }
        return FileOperationResult(completedSources: completed, errors: errors, needsPermission: needsPermission)
    }

    /// Hears about each item inside a folder being deleted, and can stop it.
    private nonisolated final class RemovalWatcher: NSObject, FileManagerDelegate {
        private let shouldRemove: (URL) -> Bool

        init(shouldRemove: @escaping (URL) -> Bool) {
            self.shouldRemove = shouldRemove
        }

        func fileManager(_ fileManager: FileManager, shouldRemoveItemAt url: URL) -> Bool {
            shouldRemove(url)
        }
    }

    private nonisolated func isPermissionError(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain {
            if error.code == NSFileWriteNoPermissionError || error.code == NSFileReadNoPermissionError { return true }
        }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(EACCES) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EACCES)
        }
        return false
    }

    private nonisolated func makePlan(
        for item: TransferItem,
        operation: FileOperationProgress.Operation
    ) throws -> RootPlan {
        let source = item.source
        let destination = item.destination
        let values = try source.resourceValues(forKeys: [.isDirectoryKey])
        let isDirectory = values.isDirectory ?? false

        if isDirectory && destination.isSameOrInside(source) {
            throw FileOperationError.destinationInsideSource
        }

        let nodes = try buildNodes(
            source: source,
            destination: destination,
            isDirectory: isDirectory
        )

        let usesDirectMove = operation == .move && isSameVolume(source, destination.deletingLastPathComponent())
        let requiresCleanup = operation == .move && !usesDirectMove

        return RootPlan(
            source: source,
            destination: destination,
            replacing: item.replacing,
            nodes: nodes,
            usesDirectMove: usesDirectMove,
            requiresCleanup: requiresCleanup,
            progressUnitCount: nodes.count + (requiresCleanup ? 1 : 0)
        )
    }

    private nonisolated func buildNodes(source: URL, destination: URL, isDirectory: Bool? = nil) throws -> [PlannedNode] {
        let fileManager = FileManager.default
        let directory: Bool
        if let isDirectory {
            directory = isDirectory
        } else {
            directory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory ?? false
        }

        guard directory else {
            return [PlannedNode(source: source, destination: destination, kind: .item)]
        }

        var nodes: [PlannedNode] = [
            PlannedNode(source: source, destination: destination, kind: .directory)
        ]

        let children = try fileManager.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ).sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        for child in children {
            let childDestination = destination.appendingPathComponent(child.lastPathComponent)
            let childIsDirectory = (try child.resourceValues(forKeys: [.isDirectoryKey])).isDirectory ?? false
            nodes.append(contentsOf: try buildNodes(
                source: child,
                destination: childDestination,
                isDirectory: childIsDirectory
            ))
        }

        return nodes
    }

    /// Copies permissions, dates, tags and other attributes, as far as the
    /// destination's disk can store them. Files get theirs from `copyItem`.
    private nonisolated func copyFolderMetadata(from source: URL, to destination: URL, fileManager: FileManager) {
        copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW))
        // `copyfile` leaves this out.
        if let created = (try? fileManager.attributesOfItem(atPath: source.path))?[.creationDate] {
            try? fileManager.setAttributes([.creationDate: created], ofItemAtPath: destination.path)
        }
    }

    /// Deletes the originals of a move to another disk, once they're all copied.
    /// The copy can take a while, so anything added or changed since is kept.
    /// Returns the first item that couldn't be deleted and a list of those kept.
    private nonisolated func removeOriginals(_ copied: [CopiedNode], fileManager: FileManager) -> [Error] {
        lazy var known = Set(copied.map(\.source.path))
        var kept: [String] = []
        var failure: Error?

        // Backwards, so a folder comes after everything in it.
        for node in copied.reversed() {
            switch node.kind {
            case .item:
                guard let version = FileVersion(of: node.source) else { continue }
                guard version == node.version else {
                    kept.append(node.source.lastPathComponent)
                    continue
                }
                do {
                    try fileManager.removeItem(at: node.source)
                } catch {
                    failure = failure ?? error
                }
            case .directory:
                // Unlike `removeItem`, this can't delete what's still inside.
                guard rmdir(node.source.path) != 0, errno != ENOENT else { continue }
                if errno == ENOTEMPTY {
                    let left = (try? fileManager.contentsOfDirectory(at: node.source, includingPropertiesForKeys: nil)) ?? []
                    kept += left.filter { !known.contains($0.path) }.map(\.lastPathComponent)
                } else {
                    failure = failure ?? POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }

        var problems = [failure].compactMap { $0 }
        if !kept.isEmpty { problems.append(FileOperationError.changedDuringMove(names: kept.sorted())) }
        return problems
    }

    /// Hides an item that is about to be replaced, so it can be put back if
    /// the transfer doesn't finish.
    private nonisolated func setAside(_ url: URL, fileManager: FileManager) throws -> URL {
        // Leaves out most of a long name, since names are limited to 255 bytes.
        let name = url.lastPathComponent.prefix(40)
        let hidden = url.deletingLastPathComponent()
            .appendingPathComponent(".\(name).betterfinder-\(UUID().uuidString)")
        try fileManager.moveItem(at: url, to: hidden)
        return hidden
    }

    /// Removes a partial transfer and puts back the item it was replacing.
    /// Throws only if that item couldn't be put back.
    private nonisolated func undo(_ plan: RootPlan, restoring oldItem: URL?, fileManager: FileManager) throws {
        // A direct move leaves nothing behind when it fails.
        let hasPartialCopy = !plan.usesDirectMove && plan.destination.itemExists

        guard let oldItem else {
            if hasPartialCopy { removePartialCopy(at: plan.destination, fileManager: fileManager) }
            return
        }

        // The old item goes back first, in case the partial copy can't be deleted.
        let partialCopy = hasPartialCopy ? try setAside(plan.destination, fileManager: fileManager) : nil
        try fileManager.moveItem(at: oldItem, to: plan.destination)
        if let partialCopy { removePartialCopy(at: partialCopy, fileManager: fileManager) }
    }

    /// Copies of locked files are locked too, which blocks deleting them.
    private nonisolated func removePartialCopy(at url: URL, fileManager: FileManager) {
        guard (try? fileManager.removeItem(at: url)) == nil else { return }

        let contents = (try? fileManager.subpathsOfDirectory(atPath: url.path)) ?? []
        for path in [url.path] + contents.map({ url.appendingPathComponent($0).path }) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_flags & UInt32(UF_IMMUTABLE) != 0 else { continue }
            lchflags(path, info.st_flags & ~UInt32(UF_IMMUTABLE))
        }
        try? fileManager.removeItem(at: url)
    }

    private nonisolated func isSameVolume(_ source: URL, _ destinationDirectory: URL) -> Bool {
        let sourceIdentifier = try? source.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let destinationIdentifier = try? destinationDirectory.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject

        guard let sourceIdentifier, let destinationIdentifier else {
            return false
        }

        return sourceIdentifier == destinationIdentifier
    }

    private nonisolated func errorMessage(
        for operation: FileOperationProgress.Operation,
        source: URL,
        error: Error
    ) -> String {
        "Couldn't \(operation.infinitive) \"\(source.lastPathComponent)\": \(error.localizedDescription)"
    }
}
