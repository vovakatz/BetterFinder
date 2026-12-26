import Foundation

extension Int64 {
    nonisolated var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .file)
    }
}
