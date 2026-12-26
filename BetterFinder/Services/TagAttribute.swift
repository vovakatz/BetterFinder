import Foundation

/// The tags saved with a file, in the format that Finder uses: a list of
/// names, each followed by the number of its color on a second line.
///
/// `URLResourceValues.tagNames` leaves out the colors, and setting it removes
/// them from every tag but the seven standard ones.
nonisolated enum TagAttribute {
    private static let tagsName = "com.apple.metadata:_kMDItemUserTags"
    private static let finderInfoName = "com.apple.FinderInfo"

    /// The color is `.none` for tags that were saved without one.
    static func read(from url: URL) -> [FileTag] {
        if let data = value(of: tagsName, at: url.path),
           let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String] {
            return entries.map { entry in
                let lines = entry.split(separator: "\n", maxSplits: 1)
                let color = lines.count > 1 ? Int(lines[1]).flatMap(TagColor.init) : nil
                return FileTag(name: lines.first.map(String.init) ?? "", color: color ?? .none)
            }
        }
        // Older software saves only a label, which macOS shows as a tag.
        var url = url
        url.removeAllCachedResourceValues()
        let names = (try? url.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []
        return names.map { FileTag(name: $0, color: .none) }
    }

    static func write(_ tags: [FileTag], to url: URL) throws {
        // First, or macOS would make a tag of the label once the tags are gone.
        try writeLabel(tags.last { $0.color != .none }?.color ?? .none, to: url)
        guard !tags.isEmpty else { return try setValue(nil, of: tagsName, at: url) }
        let entries = tags.map { "\($0.name)\n\($0.color.rawValue)" }
        try setValue(PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0), of: tagsName, at: url)
    }

    /// Finder's older way to color a file, which can only be one color.
    private static func writeLabel(_ color: TagColor, to url: URL) throws {
        let old = value(of: finderInfoName, at: url.path)
        var info = [UInt8](old ?? Data())
        info += [UInt8](repeating: 0, count: max(0, 32 - info.count))
        info[9] = info[9] & ~0x0e | UInt8(color.rawValue) << 1
        let new = info.contains { $0 != 0 } ? Data(info) : nil
        if new != old { try setValue(new, of: finderInfoName, at: url) }
    }

    private static func value(of name: String, at path: String) -> Data? {
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, $0.count, 0, 0) }
        return count > 0 ? data.prefix(count) : nil
    }

    private static func setValue(_ data: Data?, of name: String, at url: URL) throws {
        let result = if let data {
            data.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, $0.count, 0, 0) }
        } else {
            removexattr(url.path, name, 0)
        }
        guard result != 0, !(data == nil && errno == ENOATTR) else { return }
        switch errno {
        case EACCES, EPERM: throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        case EROFS: throw CocoaError(.fileWriteVolumeReadOnly, userInfo: [NSFilePathErrorKey: url.path])
        case let code: throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
