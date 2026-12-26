import Foundation

/// How a text file is stored, so that saving it doesn't change that.
nonisolated struct TextFormat: Equatable, Sendable {
    var encoding: String.Encoding
    /// The bytes some files start with to name their encoding.
    var mark = Data()

    static let utf8 = TextFormat(encoding: .utf8)

    /// What a file is, going by its name.
    enum Kind {
        case text
        /// Has no extension, or one that macOS doesn't know.
        case unknown
        /// Something else, but it could still be text. Such as a TypeScript
        /// file, since macOS takes .ts for a video.
        case other
    }

    /// `text` as it's stored in the file, or nil if the encoding doesn't have
    /// all of its characters.
    func data(for text: String) -> Data? {
        text.data(using: encoding).map { mark + $0 }
    }

    /// Nil if the file doesn't look like text.
    static func read(_ file: URL, as kind: Kind) throws -> (text: String, format: TextFormat)? {
        let data = try Data(contentsOf: file)

        // UTF-32 first, since its mark starts with the one for UTF-16.
        let marks: [([UInt8], String.Encoding)] = [
            ([0xFF, 0xFE, 0, 0], .utf32LittleEndian), ([0, 0, 0xFE, 0xFF], .utf32BigEndian),
            ([0xEF, 0xBB, 0xBF], .utf8), ([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian),
        ]
        for (mark, encoding) in marks where data.starts(with: mark) {
            let format = TextFormat(encoding: encoding, mark: Data(mark))
            if let text = format.text(in: data) { return (text, format) }
        }

        if kind != .text, data.contains(0) { return nil }

        let utf8Text = TextFormat.utf8.text(in: data)
        // Text in UTF-8 is hardly ever valid by chance, unless it's all ASCII.
        if let utf8Text, data.contains(where: { $0 >= 0x80 }) { return (utf8Text, .utf8) }
        if let noted = notedEncoding(of: file), noted != .utf8 {
            let format = TextFormat(encoding: noted)
            if let text = format.text(in: data) { return (text, format) }
        }
        if let utf8Text { return (utf8Text, .utf8) }

        guard kind != .other, let guess = guess(data) else { return nil }
        if kind == .unknown, guess.text.unicodeScalars.contains(where: isControl) { return nil }
        return guess
    }

    /// Nil unless it can be saved again without changing anything else.
    private func text(in data: Data) -> String? {
        guard let text = String(data: data.dropFirst(mark.count), encoding: encoding), self.data(for: text) == data else { return nil }
        return text
    }

    private static func guess(_ data: Data) -> (text: String, format: TextFormat)? {
        let detected = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: nil, usedLossyConversion: nil)
        // Latin-1 comes last, as it has a character for every byte.
        for encoding in [String.Encoding(rawValue: detected), .windowsCP1252, .isoLatin1] where encoding.rawValue != 0 {
            let format = TextFormat(encoding: encoding)
            guard let text = format.text(in: data) else { continue }
            // Many encodings have é in the same place. This is by far the most
            // common of them, and has more of the characters people type.
            let usual = TextFormat(encoding: .windowsCP1252)
            return (text, usual.text(in: data) == text ? usual : format)
        }
        return nil
    }

    private static func isControl(_ character: Unicode.Scalar) -> Bool {
        character.properties.generalCategory == .control && !"\t\n\r\u{0C}\u{1B}".unicodeScalars.contains(character)
    }

    // MARK: - The encoding noted with a file

    private static let noteName = "com.apple.TextEncoding"

    /// macOS notes the encoding when an app such as TextEdit saves text, in the
    /// form "windows-1252;1280".
    private static func notedEncoding(of file: URL) -> String.Encoding? {
        var buffer = [UInt8](repeating: 0, count: 200)
        let count = getxattr(file.path, noteName, &buffer, buffer.count, 0, 0)
        guard count > 0 else { return nil }
        let parts = String(decoding: buffer.prefix(count), as: UTF8.self).split(separator: ";")
        guard parts.count == 2, let number = UInt32(parts[1]), CFStringIsEncodingAvailable(number) else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(number))
    }

    static func hasNote(_ file: URL) -> Bool { getxattr(file.path, noteName, nil, 0, 0, 0) >= 0 }

    /// Notes the encoding with the file, so that nothing has to guess it.
    func note(with file: URL) {
        let number = CFStringConvertNSStringEncodingToEncoding(encoding.rawValue)
        guard let name = CFStringConvertEncodingToIANACharSetName(number) as String? else { return }
        let note = "\(name);\(number)"
        setxattr(file.path, Self.noteName, note, note.utf8.count, 0, 0)
    }
}
