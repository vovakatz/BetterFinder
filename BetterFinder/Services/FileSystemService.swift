import Foundation
import UniformTypeIdentifiers

struct FileSystemService {
    nonisolated static let resourceKeys: Set<URLResourceKey> = [
        .nameKey,
        .isDirectoryKey,
        .isPackageKey,
        .isHiddenKey,
        .fileSizeKey,
        .contentModificationDateKey,
        .localizedTypeDescriptionKey,
        .tagNamesKey,
    ]

    private nonisolated struct LoadedFileMetadata: SortableFile, Sendable {
        let url: URL
        let name: String
        let isDirectory: Bool
        let isPackage: Bool
        let isHidden: Bool
        let fileSize: Int64
        let dateModified: Date?
        let kind: String
        let tags: [FileTag]
    }

    func loadContents(
        of url: URL,
        showHiddenFiles: Bool,
        sortedBy criteria: SortCriteria,
        onlyImages: Bool = false
    ) async throws -> [FileItem] {
        let metadata = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try self.loadMetadata(
                        of: url,
                        showHiddenFiles: showHiddenFiles,
                        sortedBy: criteria,
                        onlyImages: onlyImages
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        return metadata.map { item in
            FileItem(
                id: item.url,
                name: item.name,
                isDirectory: item.isDirectory,
                isPackage: item.isPackage,
                isHidden: item.isHidden,
                fileSize: item.fileSize,
                dateModified: item.dateModified,
                kind: item.kind,
                icon: FileIconProvider.shared.placeholderIcon(isDirectory: item.isDirectory),
                deferredIconURL: item.url,
                tags: TagService.shared.resolve(item.tags)
            )
        }
    }

    /// Whether a folder's contents differ from what was loaded. False if it
    /// can't be read, such as while a server is out of reach.
    func hasChanged(_ folder: URL, since items: [FileItem], showHiddenFiles: Bool) async -> Bool {
        let known = Dictionary(items.map { ($0.url.lastPathComponent, FileState($0.dateModified, $0.fileSize)) }) { first, _ in first }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
                let contents = try? FileManager.default.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: Array(keys), options: showHiddenFiles ? [] : [.skipsHiddenFiles]
                )
                guard let contents else { return continuation.resume(returning: false) }
                let current = contents.compactMap { url in
                    (try? url.resourceValues(forKeys: keys)).map { (url.lastPathComponent, FileState($0.contentModificationDate, Int64($0.fileSize ?? 0))) }
                }
                continuation.resume(returning: current.count != known.count || current.contains { known[$0.0] != $0.1 })
            }
        }
    }

    private nonisolated struct FileState: Equatable, Sendable {
        let date: Date?
        let size: Int64
        init(_ date: Date?, _ size: Int64) { self.date = date; self.size = size }
    }

    private nonisolated func loadMetadata(
        of url: URL,
        showHiddenFiles: Bool,
        sortedBy criteria: SortCriteria,
        onlyImages: Bool
    ) throws -> [LoadedFileMetadata] {
        let fm = FileManager.default
        var contents = try fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: Array(Self.resourceKeys) + (onlyImages ? [.contentTypeKey] : []),
            options: showHiddenFiles ? [] : [.skipsHiddenFiles]
        )
        if onlyImages {
            contents = contents.filter { (try? $0.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.conforms(to: .image) == true }
        }

        let items: [LoadedFileMetadata] = contents.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Self.resourceKeys) else {
                return nil
            }
            let isDir = values.isDirectory ?? false
            let isPackage = values.isPackage ?? false
            return LoadedFileMetadata(
                url: url,
                name: values.name ?? url.lastPathComponent,
                isDirectory: isDir && !isPackage,
                isPackage: isPackage,
                isHidden: values.isHidden ?? false,
                fileSize: Int64(values.fileSize ?? 0),
                dateModified: values.contentModificationDate,
                kind: values.localizedTypeDescription ?? "Unknown",
                tags: values.tagNames?.isEmpty == false ? TagAttribute.read(from: url) : []
            )
        }

        return criteria.sort(items)
    }

    /// The size of everything in a folder or package, hidden files included.
    nonisolated static func totalSize(of url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.fileSizeKey, .isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isDirectory != true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}
