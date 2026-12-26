import AppKit

private let windows1251 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsCyrillic.rawValue)))
private let hintName = "com.apple.TextEncoding"

private func hex(_ data: Data?) -> String { (data ?? Data()).prefix(40).map { String(format: "%02x", $0) }.joined() }

private func hint(_ url: URL) -> String? {
    var buffer = [UInt8](repeating: 0, count: 200)
    let count = getxattr(url.path, hintName, &buffer, buffer.count, 0, 0)
    return count < 0 ? nil : String(decoding: buffer.prefix(count), as: UTF8.self)
}

func runTextFormatTests() async {
    @MainActor func write(_ box: Sandbox, _ name: String, _ data: Data) throws -> URL {
        let url = try box.file(name)
        try data.write(to: url)
        return url
    }

    await test("reading text") { box in
        let long = "Ein schöner Tag für Größe und Übermut, naïve Fußgänger genießen Käse.\n"
        let french = "Déjà vu : l'été à la plage, ça va être très agréable. Où êtes-vous ?\n"
        let quotes = "“Quoted” – it’s €5\n"
        let russian = "Съешь же ещё этих мягких французских булок, да выпей чаю.\n"
        let japanese = "これは日本語のテキストです。漢字とかなが混ざっています。\n"
        let cases: [(String, String, String.Encoding)] = [
            ("utf8", "naïve 🙂\n", .utf8), ("empty", "", .utf8), ("ascii", "plain\n", .utf8),
            ("latin1", "café\n", .isoLatin1), ("german", long, .isoLatin1), ("french", french, .isoLatin1),
            ("windows", quotes, .windowsCP1252), ("russian", russian, windows1251), ("japanese", japanese, .shiftJIS),
        ]
        for (name, text, encoding) in cases {
            let data = text.data(using: encoding)!
            let read = try TextFormat.read(try write(box, name, data), as: .text)
            check(read?.text == text, "read \(name): \(read?.text.debugDescription ?? "nil")")
            check(read?.format.data(for: text) == data, "read \(name): same bytes back \(hex(read?.format.data(for: text)))")
        }
    }

    await test("reading text that names its encoding") { box in
        let text = "héllo 🙂\n"
        let marks: [(String, [UInt8], String.Encoding)] = [
            ("utf8", [0xEF, 0xBB, 0xBF], .utf8), ("utf16le", [0xFF, 0xFE], .utf16LittleEndian), ("utf16be", [0xFE, 0xFF], .utf16BigEndian),
            ("utf32le", [0xFF, 0xFE, 0, 0], .utf32LittleEndian), ("utf32be", [0, 0, 0xFE, 0xFF], .utf32BigEndian),
        ]
        for (name, mark, encoding) in marks {
            let url = try write(box, name, Data(mark) + text.data(using: encoding)!)
            let read = try TextFormat.read(url, as: .unknown)
            check(read?.text == text, "marked \(name): \(read?.text.debugDescription ?? "nil")")
            guard let read else { continue }
            let file = EditedFile(url: url, text: read.text, date: nil, format: read.format)
            file.text = "é"
            try file.save()
            check(try Data(contentsOf: url) == Data(mark) + "é".data(using: encoding)!, "marked \(name): kept when saving \(hex(try? Data(contentsOf: url)))")
        }
    }

    await test("reading with the encoding macOS noted") { box in
        @MainActor func noted(_ name: String, _ bytes: [UInt8], _ encoding: String) throws -> URL {
            let url = try write(box, name, Data(bytes))
            setxattr(url.path, hintName, encoding, encoding.utf8.count, 0, 0)
            return url
        }
        // 0x8E is é in Mac Roman and Ž in Windows Latin 1.
        let mac = try TextFormat.read(try noted("mac", [0x63, 0x61, 0x66, 0x8E], "macintosh;0"), as: .text)
        check(mac?.text == "café" && mac?.format.encoding == .macOSRoman, "noted: used \(mac?.text ?? "nil")")
        let plain = try TextFormat.read(try noted("plain", Array("cafe".utf8), "iso-8859-1;513"), as: .text)
        check(plain?.format.encoding == .isoLatin1, "noted: used for plain text")
        let stale = try TextFormat.read(try noted("stale", Array("café".utf8), "iso-8859-1;513"), as: .text)
        check(stale?.text == "café" && stale?.format == .utf8, "noted: UTF-8 wins if it fits \(stale?.text ?? "nil")")
        let odd = try TextFormat.read(try noted("odd", Array("café".utf8), "nonsense"), as: .text)
        check(odd?.text == "café", "noted: nonsense ignored")
    }

    await test("telling text from other files") { box in
        let binary = try write(box, "binary", Data([0x7F, 0x45, 0x4C, 0x46, 0, 1, 2, 0, 0xFF, 0x10]))
        check(try TextFormat.read(binary, as: .unknown) == nil && TextFormat.read(binary, as: .other) == nil, "binary: not text")
        let controls = try write(box, "controls", Data([0x01, 0x02, 0xE9, 0x03, 0x90, 0x41]))
        check(try TextFormat.read(controls, as: .unknown) == nil, "control characters: not text")
        let zeros = try write(box, "zeros", Data([0x41, 0, 0, 0x42]))
        check(try TextFormat.read(zeros, as: .unknown) == nil && TextFormat.read(zeros, as: .other) == nil, "zeros: not text")
        // macOS takes this for Romanian, which has the same letters but no £.
        let menu = try write(box, "menu.txt", "Café crème brûlée\n".data(using: .isoLatin1)!)
        let read = try TextFormat.read(menu, as: .text)
        check(read?.text == "Café crème brûlée\n" && read?.format.encoding == .windowsCP1252, "guess: the usual encoding if it reads the same \(read.map { String.localizedName(of: $0.format.encoding) } ?? "")")
        check(read?.format.data(for: "Crème £5\n") == "Crème £5\n".data(using: .isoLatin1), "guess: £ can be typed")

        let latin = try write(box, "README", "Größe\n".data(using: .isoLatin1)!)
        check(try TextFormat.read(latin, as: .unknown)?.text == "Größe\n", "no extension: read as text")
        check(try TextFormat.read(latin, as: .other) == nil, "a kind that isn't text: not guessed")
        let script = try write(box, "a.ts", Data("let é = 1\n".utf8))
        check(try TextFormat.read(script, as: .other)?.text == "let é = 1\n", "a kind that isn't text: UTF-8 is still text")
        check((try? TextFormat.read(box.url("missing"), as: .text)) == nil, "missing file: no text")
    }

    await test("saving in the file's encoding") { box in
        let url = try write(box, "a.txt", "café\n".data(using: .isoLatin1)!)
        @MainActor func open() throws -> EditedFile {
            let read = try TextFormat.read(url, as: .text)
            return EditedFile(url: url, text: read?.text ?? "", date: EditedFile.modificationDate(of: url), format: read?.format ?? .utf8)
        }
        let file = try open()
        file.text = "cafés\n"
        try file.save()
        check(try Data(contentsOf: url) == "cafés\n".data(using: .isoLatin1)!, "save: Latin-1 stays Latin-1 \(hex(try? Data(contentsOf: url)))")
        check(try open().text == "cafés\n", "save: reads back")

        file.text = "cafés 🙂\n"
        check((try? file.save()) == nil && file.hasChanges, "save: 🙂 isn't in Latin-1")
        check(try Data(contentsOf: url) == "cafés\n".data(using: .isoLatin1)!, "save: file untouched")

        var alerts: [String] = []
        var button = NSApplication.ModalResponse.alertSecondButtonReturn
        ConflictPrompt.answer = { alerts.append($0.messageText + " " + $0.buttons.map(\.title).joined(separator: "|")); return button }
        defer { ConflictPrompt.answer = nil }
        let refused = try await EditPrompt.save(file, in: nil)
        check(!refused && file.hasChanges && alerts == ["“a.txt” can’t be saved with its text encoding. Save as UTF-8|Cancel"], "save: asks \(alerts)")
        check(try Data(contentsOf: url) == "cafés\n".data(using: .isoLatin1)!, "save: canceled, file untouched")

        button = .alertFirstButtonReturn
        let saved = try await EditPrompt.save(file, in: nil)
        check(saved && !file.hasChanges && alerts.count == 2, "save: as UTF-8")
        check(try Data(contentsOf: url) == Data("cafés 🙂\n".utf8), "save: UTF-8 on disk")
        check(try open().text == "cafés 🙂\n" && hint(url)?.hasPrefix("utf-8") != false, "save: old encoding forgotten \(hint(url) ?? "none")")
        file.text = "again\n"
        check(try await EditPrompt.save(file, in: nil) && alerts.count == 2, "save: asks once")
    }

    await test("leaving a file that needs UTF-8") { box in
        let url = try write(box, "a.txt", "café\n".data(using: .isoLatin1)!)
        let read = try TextFormat.read(url, as: .text)
        let file = EditedFile(url: url, text: read?.text ?? "", date: nil, format: read?.format ?? .utf8)
        file.text = "🙂"
        var alerts: [String] = []
        // Save, Cancel, Save, Save as UTF-8.
        var buttons: [NSApplication.ModalResponse] = [.alertFirstButtonReturn, .alertSecondButtonReturn, .alertFirstButtonReturn, .alertFirstButtonReturn]
        ConflictPrompt.answer = { alerts.append($0.messageText); return buttons.isEmpty ? .alertSecondButtonReturn : buttons.removeFirst() }
        defer { ConflictPrompt.answer = nil }
        await EditPrompt.saveBeforeLeaving(file, in: nil)
        check(alerts.count == 4 && box.read("a.txt") == "🙂" && !file.hasChanges, "leave: Cancel asks again, then saved \(alerts)")
    }
}
