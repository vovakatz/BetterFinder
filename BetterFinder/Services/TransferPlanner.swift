import Foundation

/// One item to copy or move, with its exact destination.
nonisolated struct TransferItem: Sendable, Equatable {
    let source: URL
    let destination: URL
    /// The item the user agreed to replace, if any. Anything else found at
    /// `destination` when the transfer runs must be left alone.
    let replacing: FileIdentity?

    var replacesExisting: Bool { replacing != nil }
}

nonisolated enum ConflictChoice: Sendable {
    case keepBoth
    case replace
}

nonisolated struct ConflictAnswer: Sendable {
    let choice: ConflictChoice
    let applyToAll: Bool
}

/// A source whose name is already taken in the destination.
nonisolated struct TransferConflict: Sendable {
    let source: URL
    let destination: URL
    /// False for packages and links, which behave like files.
    let existingIsFolder: Bool
    /// False when replacing would destroy something in the same transfer.
    let canReplace: Bool
    /// Unresolved conflicts, including this one.
    let remaining: Int
}

/// Decides where each item of a copy or move goes, asking about name
/// conflicts. Changes nothing on disk.
nonisolated enum TransferPlanner {
    private struct Candidate {
        let source: URL
        let destination: URL
        /// The source is already in the destination folder.
        let isInPlace: Bool
        let isConflict: Bool
        /// What is at `destination` now.
        let existing: FileIdentity?
    }

    static func hasConflicts(
        sources: [URL],
        destination: URL,
        operation: FileOperationProgress.Operation
    ) -> Bool {
        candidates(sources: sources, destination: destination, operation: operation).contains(where: \.isConflict)
    }

    /// Returns nil if the user cancelled, which `ask` signals by returning nil.
    @MainActor
    static func plan(
        sources: [URL],
        destination: URL,
        operation: FileOperationProgress.Operation,
        ask: (TransferConflict) async -> ConflictAnswer?
    ) async -> [TransferItem]? {
        let candidates = candidates(sources: sources, destination: destination, operation: operation)
        let sourceNames = Set(candidates.map { nameKey($0.source.lastPathComponent) })
        // Replacing any of these would destroy something being transferred.
        let sourcesAndAncestors = FileIdentity.withAncestors(of: candidates.map(\.source))
        var claimedNames: Set<String> = []
        var remaining = candidates.count(where: \.isConflict)
        var choiceForAll: ConflictChoice?
        var items: [TransferItem] = []

        func add(_ source: URL, as destination: URL, replacing: FileIdentity? = nil) {
            claimedNames.insert(nameKey(destination.lastPathComponent))
            items.append(TransferItem(source: source, destination: destination, replacing: replacing))
        }

        func freeDestination(for source: URL, suffix: String, firstNumber: Int) -> URL {
            availableURL(for: source, in: destination, suffix: suffix, firstNumber: firstNumber) {
                claimedNames.contains($0) || sourceNames.contains($0)
            }
        }

        for candidate in candidates {
            if candidate.isInPlace {
                add(candidate.source, as: freeDestination(for: candidate.source, suffix: " copy", firstNumber: 1))
                continue
            }

            guard candidate.isConflict else {
                add(candidate.source, as: candidate.destination)
                continue
            }

            let canReplace = !claimedNames.contains(nameKey(candidate.destination.lastPathComponent))
                && candidate.existing.map { !sourcesAndAncestors.contains($0) } ?? false

            let choice: ConflictChoice
            if let choiceForAll, choiceForAll == .keepBoth || canReplace {
                choice = choiceForAll
            } else {
                let conflict = TransferConflict(
                    source: candidate.source,
                    destination: candidate.destination,
                    existingIsFolder: isPlainFolder(candidate.destination),
                    canReplace: canReplace,
                    remaining: remaining
                )
                guard let answer = await ask(conflict) else { return nil }
                choice = canReplace ? answer.choice : .keepBoth
                if answer.applyToAll { choiceForAll = choice }
            }
            remaining -= 1

            switch choice {
            case .replace:
                add(candidate.source, as: candidate.destination, replacing: candidate.existing)
            case .keepBoth:
                add(candidate.source, as: freeDestination(for: candidate.source, suffix: "", firstNumber: 2))
            }
        }

        return items
    }

    /// Sorted sources, without those a move would leave where they are.
    private static func candidates(
        sources: [URL],
        destination: URL,
        operation: FileOperationProgress.Operation
    ) -> [Candidate] {
        var seenNames: Set<String> = []
        var resolvedFolders: [String: String] = [:]
        func resolved(_ folder: URL) -> String {
            if let known = resolvedFolders[folder.path] { return known }
            let path = folder.fullyResolvedPath
            resolvedFolders[folder.path] = path
            return path
        }
        var result: [Candidate] = []

        for source in sources.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
            let target = destination.appendingPathComponent(source.lastPathComponent)
            let isInPlace = resolved(source.deletingLastPathComponent()) == resolved(destination)
            if isInPlace, case .move = operation { continue }

            let isNewName = seenNames.insert(nameKey(source.lastPathComponent)).inserted
            let existing = FileIdentity(of: target)
            result.append(Candidate(
                source: source,
                destination: target,
                isInPlace: isInPlace,
                isConflict: !isInPlace && (!isNewName || existing != nil),
                existing: existing
            ))
        }

        return result
    }

    /// "Report" + suffix + number + ".pdf". The number is left out when it is 1.
    private static func availableURL(
        for source: URL,
        in folder: URL,
        suffix: String,
        firstNumber: Int,
        isTaken: (String) -> Bool
    ) -> URL {
        let name = source.lastPathComponent as NSString
        // A dot in a folder's name isn't an extension.
        let fileExtension = isPlainFolder(source) ? "" : name.pathExtension
        let stem = fileExtension.isEmpty ? name as String : name.deletingPathExtension

        var number = firstNumber
        while true {
            var candidate = stem + suffix
            if number > 1 { candidate += " \(number)" }
            if !fileExtension.isEmpty { candidate += ".\(fileExtension)" }

            let url = folder.appendingPathComponent(candidate)
            if !isTaken(nameKey(candidate)) && !url.itemExists { return url }
            number += 1
        }
    }

    /// macOS volumes usually ignore case and Unicode form in names. Folding,
    /// unlike lowercasing, also matches pairs such as "ß" and "ss".
    private static func nameKey(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    private static func isPlainFolder(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        return values?.isDirectory == true && values?.isPackage != true
    }
}
