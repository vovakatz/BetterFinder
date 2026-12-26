import Foundation
import CoreServices

/// Reports what a folder's own monitor doesn't: files in it that were changed,
/// and tags set by Finder or other apps. Covers subfolders too, but not
/// changes made by other computers on a network disk.
final class FolderObserver {
    private var stream: FSEventStreamRef?
    var onXattrChange: ((URL) -> Void)?
    /// Gets the paths of the folders whose listing may be out of date, or nil if
    /// that could be any of them.
    var onFilesChange: ((Set<String>?) -> Void)?

    func start(watching directories: URL...) {
        stop()

        let pathsToWatch = directories.map(\.path) as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let flags = UInt32(
            kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagUseCFTypes
        )

        let callback: FSEventStreamCallback = { _, contextInfo, numEvents, eventPaths, eventFlags, _ in
            guard let contextInfo else { return }
            let observer = Unmanaged<FolderObserver>.fromOpaque(contextInfo).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            let changed = FolderObserver.changedFolders(paths: paths, flags: (0..<numEvents).map { eventFlags[$0] })
            if changed != [] {
                DispatchQueue.main.async { observer.onFilesChange?(changed) }
            }
            for i in 0..<numEvents {
                let flags = eventFlags[i]
                if flags & UInt32(kFSEventStreamEventFlagItemXattrMod) != 0 {
                    let path = paths[i]
                    let url = URL(fileURLWithPath: path)
                    DispatchQueue.main.async {
                        observer.onXattrChange?(url)
                    }
                }
            }
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            flags
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private nonisolated static func changedFolders(paths: [String], flags: [FSEventStreamEventFlags]) -> Set<String>? {
        let isIncomplete = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let isChange = UInt32(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemInodeMetaMod)
        let isAddedOrGone = UInt32(
            kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
        )
        var folders: Set<String> = []
        for (path, flags) in zip(paths, flags) {
            if flags & isIncomplete != 0 { return nil }
            let folder = (path as NSString).deletingLastPathComponent
            if flags & isChange != 0 { folders.insert(folder) }
            // That changes the date of the folder it's in, which is listed one level up.
            if flags & isAddedOrGone != 0 { folders.insert((folder as NSString).deletingLastPathComponent) }
        }
        return folders
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit {
        stop()
    }
}
