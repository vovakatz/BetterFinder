import Foundation

/// Copies single files. `FileManager.copyItem` can't report progress or be
/// stopped, which matters when one file takes minutes.
nonisolated enum FileCopier {
    /// Copies a file along with everything known about it. On the same disk
    /// that's a clone, which takes no time or space.
    ///
    /// `shouldContinue` is told how many bytes have been copied. If it returns
    /// false, this throws `CancellationError` and leaves a partial file behind.
    static func copy(_ source: URL, to destination: URL, shouldContinue: @escaping (Int64) -> Bool) throws {
        var info = stat()
        guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            // Links and other special files have nothing to report on.
            return try FileManager.default.copyItem(at: source, to: destination)
        }

        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let watcher = Watcher(shouldContinue)
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(watcher).toOpaque())
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(watch, to: UnsafeRawPointer.self))

        // "Clone" falls back to a full copy, and "sparse" leaves holes as holes.
        let flags = COPYFILE_CLONE | COPYFILE_ALL | COPYFILE_DATA_SPARSE
        let status = withExtendedLifetime(watcher) {
            copyfile(source.path, destination.path, state, copyfile_flags_t(flags))
        }
        let code = watcher.failure ?? errno
        if watcher.isCancelled { throw CancellationError() }
        guard status == 0 else { throw error(code, source: source, destination: destination) }
        copyCreationDate(from: source, to: destination)
    }

    /// `copyfile` leaves this out. Does nothing if the disk can't store it.
    static func copyCreationDate(from source: URL, to destination: URL) {
        var info = stat()
        guard lstat(source.path, &info) == 0 else { return }
        var attributes = attrlist()
        attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        setattrlist(destination.path, &attributes, &info.st_birthtimespec, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW))
    }

    private final class Watcher {
        let shouldContinue: (Int64) -> Bool
        var isCancelled = false
        /// The `errno` of the failure that stopped the copy.
        var failure: Int32?

        init(_ shouldContinue: @escaping (Int64) -> Bool) { self.shouldContinue = shouldContinue }
    }

    private static let watch: copyfile_callback_t = { what, stage, state, _, _, context in
        guard let context else { return COPYFILE_CONTINUE }
        let watcher = Unmanaged<Watcher>.fromOpaque(context).takeUnretainedValue()

        if stage == COPYFILE_ERR {
            let code = errno
            // Not every disk can store every attribute, and the file is fine without.
            if what == COPYFILE_COPY_XATTR, ![ENOSPC, EDQUOT, EIO].contains(code) { return COPYFILE_CONTINUE }
            // Continuing would try the same thing again, forever if the disk is full.
            watcher.failure = code
            return COPYFILE_QUIT
        }

        guard what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS else { return COPYFILE_CONTINUE }
        var copied: off_t = 0
        copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
        if watcher.shouldContinue(copied) { return COPYFILE_CONTINUE }
        watcher.isCancelled = true
        return COPYFILE_QUIT
    }

    /// The error in the words `FileManager` uses for it.
    private static func error(_ code: Int32, source: URL, destination: URL) -> Error {
        let cocoaCode: CocoaError.Code
        var file = destination
        switch code {
        case EACCES, EPERM:
            let isUnreadable = access(source.path, R_OK) != 0
            cocoaCode = isUnreadable ? .fileReadNoPermission : .fileWriteNoPermission
            if isUnreadable { file = source }
        case ENOENT:
            cocoaCode = .fileNoSuchFile
            if !source.itemExists { file = source }
        case EEXIST: cocoaCode = .fileWriteFileExists
        case ENOSPC, EDQUOT: cocoaCode = .fileWriteOutOfSpace
        case EROFS: cocoaCode = .fileWriteVolumeReadOnly
        case ENAMETOOLONG: cocoaCode = .fileWriteInvalidFileName
        default: return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return CocoaError(cocoaCode, userInfo: [NSFilePathErrorKey: file.path])
    }
}
