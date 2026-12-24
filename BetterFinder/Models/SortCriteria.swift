import Foundation

enum SortField: String, CaseIterable, Codable {
    case name
    case dateModified
    case size
    case kind
}

struct SortCriteria: Equatable, Codable {
    var field: SortField = .name
    var ascending: Bool = true

    static let `default` = SortCriteria()
}

/// What a file list can be sorted by.
nonisolated protocol SortableFile {
    var name: String { get }
    var isDirectory: Bool { get }
    var fileSize: Int64 { get }
    var dateModified: Date? { get }
    var kind: String { get }
}

nonisolated extension SortCriteria {
    /// Folders come first either way.
    func sort<File: SortableFile>(_ files: [File]) -> [File] {
        files.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return ascending ? isBefore(a, b) : isBefore(b, a)
        }
    }

    private func isBefore<File: SortableFile>(_ a: File, _ b: File) -> Bool {
        switch field {
        case .name: a.name.localizedStandardCompare(b.name) == .orderedAscending
        case .dateModified: (a.dateModified ?? .distantPast) < (b.dateModified ?? .distantPast)
        case .size: a.fileSize < b.fileSize
        case .kind: a.kind.localizedStandardCompare(b.kind) == .orderedAscending
        }
    }
}
