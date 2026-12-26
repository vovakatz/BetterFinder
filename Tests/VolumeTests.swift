import Foundation

func hdiutil(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    check(process.terminationStatus == 0, "hdiutil \(arguments.first ?? "")")
}

/// Attaches a second disk at "volume" in the sandbox while `body` runs.
func withVolume(_ box: Sandbox, size: String = "10m", format: String = "APFS", _ body: () async throws -> Void) async throws {
    let image = box.url("disk.dmg").path, mount = try box.folder("volume")
    try hdiutil(["create", "-quiet", "-size", size, "-fs", format, "-volname", "bftests", image])
    try hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image])
    defer {
        // `body` may have ejected it.
        if (try? URL(filePath: mount.path).resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true {
            try? hdiutil(["detach", "-quiet", "-force", mount.path])
        }
    }
    try await body()
}

private final class Fractions: @unchecked Sendable {
    nonisolated(unsafe) var seen: [Double] = []
    nonisolated init() {}
}

/// Different every time, so nothing can be compressed or shared.
private func makeBigFile(_ url: URL, megabytes: Int) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var data = Data(count: megabytes << 20)
    data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
    try data.write(to: url)
}

/// The same for two files on a disk if one was cloned from the other.
private func cloneID(_ url: URL) -> UInt64 {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID)
    var reply = [UInt8](repeating: 0, count: 64)
    guard getattrlist(url.path, &request, &reply, reply.count, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return 0 }
    return reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) }
}

/// Moving to a second disk, which means copying and then deleting.
func runVolumeTests() async {
    await test("move to another volume") { box in
        try await withVolume(box) {
            let source = try box.file("src/a", "new")
            try box.file("volume/a", "old")
            let moved = transfer(.move, source, to: box.url("volume/a"), replacing: true)
            check(moved.allSucceeded, "volume move: succeeded")
            check(box.read("volume/a") == "new" && box.names("src").isEmpty, "volume move: moved")

            let stuck = try box.file("locked/b", "keep")
            try box.file("volume/b", "old")
            try box.chmod("locked", 0o555)
            defer { try? box.chmod("locked", 0o755) }
            let failed = transfer(.move, stuck, to: box.url("volume/b"), replacing: true)
            check(failed.errors.count == 1, "undeletable original: reported")
            check(box.read("volume/b") == "keep", "undeletable original: copy kept")
            check(box.read("locked/b") == "keep", "undeletable original: still there")
            check(!box.names("volume").contains { $0.contains(".betterfinder-") }, "undeletable original: no leftovers")
        }
    }

    await test("move to another volume while the folder changes") { box in
        try await withVolume(box) {
            for name in ["1", "2", "3", "sub/4", "sub/5", "z/6"] { try box.file("src/f/\(name)", "old") }
            let root = box.root
            let result = transfer(.move, box.url("src/f"), to: box.url("volume/f"), progress: {
                guard $0.currentItemName == "5" else { return }
                // By now everything but z has been copied.
                try? "edited".write(to: root.appending(path: "src/f/1"), atomically: true, encoding: .utf8)
                // Same size and written in place, so only the date tells.
                try? Data("new".utf8).write(to: root.appending(path: "src/f/2"))
                try? "added".write(to: root.appending(path: "src/f/sub/new"), atomically: true, encoding: .utf8)
                try? FileManager.default.removeItem(at: root.appending(path: "src/f/3"))
            })
            check(box.read("src/f/1") == "edited" && box.read("src/f/2") == "new", "changed during a move: edits kept")
            check(box.read("src/f/sub/new") == "added", "changed during a move: new file kept")
            check(box.names("src/f") == ["1", "2", "sub"] && box.names("src/f/sub") == ["new"], "changed during a move: the rest removed \(box.names("src/f"))")
            check(box.names("volume/f") == ["1", "2", "3", "sub", "z"], "changed during a move: everything copied")
            check(result.completedSources.isEmpty && result.errors.count == 1, "changed during a move: reported \(result.errors)")
            check(["“1”", "“2”", "“new”"].allSatisfy { result.errors.first?.contains($0) == true }, "changed during a move: named \(result.errors)")
        }
    }

    await test("move a folder to another volume") { box in
        try await withVolume(box) {
            try box.file("src/f/a/b/c", "deep"); try box.folder("src/f/empty")
            try FileManager.default.createSymbolicLink(at: box.url("src/f/link"), withDestinationURL: try box.file("outside/kept"))
            let result = transfer(.move, box.url("src/f"), to: box.url("volume/f"))
            check(result.allSucceeded && result.completedSources.count == 1, "volume folder move: succeeded \(result.errors)")
            check(box.names("src").isEmpty && box.read("volume/f/a/b/c") == "deep", "volume folder move: moved")
            check(box.names("volume/f") == ["a", "empty", "link"] && box.names("outside") == ["kept"], "volume folder move: link not followed")
        }
    }

    await test("move a folder that can't be removed to another volume") { box in
        try await withVolume(box) {
            for name in ["a/1", "locked/2", "z/3"] { try box.file("src/f/\(name)", "keep") }
            try box.chmod("src/f/locked", 0o555)
            defer { try? box.chmod("src/f/locked", 0o755) }
            let result = transfer(.move, box.url("src/f"), to: box.url("volume/f"))
            check(result.errors.count == 1 && result.completedSources.isEmpty, "undeletable folder: reported once \(result.errors)")
            check(box.read("src/f/locked/2") == "keep" && box.read("volume/f/locked/2") == "keep", "undeletable folder: on both disks")
            check(box.names("src/f") == ["locked"], "undeletable folder: the rest removed \(box.names("src/f"))")

            try box.file("src/g/1"); try box.file("src/g/locked/2")
            try box.chmod("src/g/locked", 0o555)
            defer { try? box.chmod("src/g/locked", 0o755) }
            let root = box.root
            let both = transfer(.move, box.url("src/g"), to: box.url("volume/g"), progress: {
                if $0.currentItemName == "2" { FileManager.default.createFile(atPath: root.appending(path: "src/g/new").path, contents: nil) }
            })
            check(both.errors.count == 2 && both.errors.last?.contains("“new”") == true, "undeletable folder: kept files reported too \(both.errors)")
        }
    }

    await test("move a folder's own metadata to another volume") { box in
        try await withVolume(box) {
            let (outer, _) = try makeFolderWithMetadata(box)
            // Otherwise what's inside couldn't be deleted afterwards.
            try box.chmod("src/outer/inner", 0o700)
            let expected = (metadata(outer), metadata(box.url("src/outer/inner")))
            let result = transfer(.move, outer, to: box.url("volume/f"))
            check(result.allSucceeded && !outer.itemExists, "volume metadata: moved \(result.errors)")
            check(metadata(box.url("volume/f")) == expected.0 && metadata(box.url("volume/f/inner")) == expected.1,
                  "volume metadata: kept \(metadata(box.url("volume/f")))")
        }
    }
}

/// Copying single files, large ones too.
func runFileCopyTests() async {
    await test("progress in words") { _ in
        @MainActor func progress(_ completed: Int, of total: Int, bytes: Int64 = 0, ofBytes totalBytes: Int64 = 0) -> FileOperationProgress {
            FileOperationProgress(operation: .copy, completedUnitCount: completed, totalUnitCount: total, currentItemName: "a",
                                  statusMessage: nil, completedBytes: bytes, totalBytes: totalBytes)
        }
        let one = progress(0, of: 1, bytes: 1_200_000_000, ofBytes: 4_000_000_000)
        check(one.counts == "1.2 GB of 4 GB" && one.title == "Copying 1.2 GB of 4 GB", "words: one file by size “\(one.counts)” “\(one.title)”")
        let several = progress(2, of: 5, bytes: 10, ofBytes: 20)
        check(several.counts == "2 of 5" && several.title == "Copying 2 of 5 items", "words: several by number “\(several.counts)” “\(several.title)”")
        let folder = progress(0, of: 1)
        check(folder.counts == "0 of 1" && folder.title == "Copying 0 of 1 item", "words: nothing to copy “\(folder.counts)” “\(folder.title)”")
    }

    await test("progress and cancel within a large file") { box in
        try await withVolume(box, size: "250m") {
            let big = box.url("src/big")
            try makeBigFile(big, megabytes: 100)
            let fractions = Fractions()
            let copied = transfer(.copy, big, to: box.url("volume/copy"), progress: { fractions.seen.append($0.fractionCompleted ?? -1) })
            let partway = fractions.seen.filter { $0 > 0 && $0 < 1 }
            check(copied.allSucceeded && FileManager.default.contentsEqual(atPath: big.path, andPath: box.url("volume/copy").path), "large file: copied whole")
            check(!partway.isEmpty && fractions.seen == fractions.seen.sorted() && fractions.seen.last == 1, "large file: progress moves \(fractions.seen)")
            try FileManager.default.removeItem(at: box.url("volume/copy"))

            for operation in [FileOperationProgress.Operation.copy, .move] {
                try box.file("volume/big", "old")
                let started = Flag()
                let result = transfer(operation, big, to: box.url("volume/big"), replacing: true, isCancelled: { started.isSet },
                                 progress: { if ($0.fractionCompleted ?? 0) > 0 { started.isSet = true } })
                check(result.completedSources.isEmpty && result.errors.isEmpty, "large file: cancelled \(result.errors)")
                check(box.read("volume/big") == "old" && !box.names("volume").contains { $0.contains("betterfinder") }, "large file: old one put back \(box.names("volume"))")
                check(big.itemExists, "large file: original kept")
            }
        }
    }

    await test("what a copied file keeps") { box in
        try await withVolume(box) {
            let file = try box.file("src/file", "text")
            check(setxattr(file.path, "com.apple.metadata:_kMDItemUserTags", "x", 1, 0, 0) == 0, "file metadata: tagged")
            try FileManager.default.setAttributes([.posixPermissions: 0o640, .creationDate: Date(timeIntervalSince1970: 1_500_000_000),
                                                   .modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
            check(transfer(.copy, file, to: box.url("src/same")).allSucceeded && transfer(.copy, file, to: box.url("volume/other")).allSucceeded, "file metadata: copied")
            check(metadata(box.url("src/same")) == metadata(file), "file metadata: same disk \(metadata(box.url("src/same")))")
            check(metadata(box.url("volume/other")) == metadata(file), "file metadata: another disk \(metadata(box.url("volume/other")))")
            check(cloneID(file) != 0 && cloneID(box.url("src/same")) == cloneID(file), "file: cloned on the same disk")

            // Mostly a hole, and bigger than the disk.
            let sparse = try box.file("src/sparse")
            let handle = try FileHandle(forWritingTo: sparse)
            try handle.truncate(atOffset: 50 << 20)
            try handle.close()
            let result = transfer(.copy, sparse, to: box.url("volume/sparse"))
            check(result.allSucceeded && FileManager.default.contentsEqual(atPath: sparse.path, andPath: box.url("volume/sparse").path), "sparse file: copied without filling it in \(result.errors)")
        }
    }

    await test("copy to a disk that can't store everything") { box in
        try await withVolume(box, format: "ExFAT") {
            try box.file("src/f/file", "text"); try box.chmod("src/f/file", 0o600)
            check(setxattr(box.url("src/f/file").path, "com.apple.metadata:_kMDItemUserTags", "x", 1, 0, 0) == 0, "exfat: tagged")
            let handle = try FileHandle(forWritingTo: try box.file("src/f/sparse"))
            try handle.truncate(atOffset: 1 << 20)
            try handle.close()
            let copied = transfer(.copy, box.url("src/f"), to: box.url("volume/f"))
            check(copied.allSucceeded && box.read("volume/f/file") == "text", "exfat: copied \(copied.errors)")
            check(FileManager.default.contentsEqual(atPath: box.url("src/f/sparse").path, andPath: box.url("volume/f/sparse").path), "exfat: holes filled in")
            let moved = transfer(.move, box.url("src/f"), to: box.url("volume/g"))
            check(moved.allSucceeded && box.names("src").isEmpty && box.read("volume/g/file") == "text", "exfat: moved \(moved.errors)")
        }
    }

    await test("errors from copying a file") { box in
        try await withVolume(box) {
            let secret = try box.file("src/secret")
            try box.chmod("src/secret", 0)
            try makeBigFile(box.url("src/big"), megabytes: 20)
            try box.folder("volume/locked"); try box.chmod("volume/locked", 0o555)
            let unreadable = transfer(.copy, secret, to: box.url("volume/secret")).errors.first ?? ""
            let full = transfer(.copy, box.url("src/big"), to: box.url("volume/big")).errors.first ?? ""
            let readOnly = transfer(.copy, try box.file("src/a"), to: box.url("volume/locked/a")).errors.first ?? ""
            check(unreadable.contains("permission"), "copy errors: unreadable “\(unreadable)”")
            check(full.contains("space"), "copy errors: disk full “\(full)”")
            check(readOnly.contains("permission"), "copy errors: folder can't be changed “\(readOnly)”")
            check(box.names("volume").filter { !$0.hasPrefix(".") } == ["locked"], "copy errors: no leftovers \(box.names("volume"))")
        }
    }
}
