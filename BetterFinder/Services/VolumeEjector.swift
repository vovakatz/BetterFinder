import AppKit
import IOKit

/// Unmounts disks and servers, and says what's in the way if it can't.
nonisolated enum VolumeEjector {
    static func canEject(_ volume: URL) -> Bool {
        let keys: Set<URLResourceKey> = [
            .volumeIsRootFileSystemKey, .volumeIsLocalKey, .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey,
        ]
        guard let values = try? volume.resourceValues(forKeys: keys) else { return false }
        return canEject(
            isRoot: values.volumeIsRootFileSystem ?? false,
            isLocal: values.volumeIsLocal ?? true,
            isInternal: values.volumeIsInternal,
            isEjectable: values.volumeIsEjectable ?? false,
            isRemovable: values.volumeIsRemovable ?? false
        )
    }

    static func canEject(isRoot: Bool, isLocal: Bool, isInternal: Bool?, isEjectable: Bool, isRemovable: Bool) -> Bool {
        // Many USB disks don't call themselves ejectable or removable. macOS
        // doesn't say whether a disk image is internal.
        !isRoot && (!isLocal || isEjectable || isRemovable || isInternal != true)
    }

    /// Unmounts the volume, and ejects its disk unless that has other volumes
    /// that are still in use.
    static func eject(_ volume: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            var options: FileManager.UnmountOptions = [.withoutUI]
            // This would unmount the others too.
            if !hasOtherVolumes(onDiskOf: volume) { options.insert(.allPartitionsAndEjectDisk) }
            do {
                try await FileManager.default.unmountVolume(at: volume, options: options)
            } catch {
                // Something else may have ejected it in the meantime.
                let path = volume.fullyResolvedPath
                if mounts().contains(where: { $0.path == path }) { throw error }
            }
        }.value
    }

    /// Why ejecting didn't work.
    static func explanation(of error: Error) -> String {
        let key = "NSFileManagerUnmountDissentingProcessIdentifierErrorKey"
        guard let id = ((error as NSError).userInfo[key] as? NSNumber)?.int32Value, id > 0 else { return error.localizedDescription }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let isKnown = proc_pidinfo(id, PROC_PIDTBSDINFO, 0, &info, size) == size
        var buffer = [CChar](repeating: 0, count: 256)
        let processName = proc_name(id, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
        if isKnown, info.pbi_ppid == UInt32(getpid()), processName == "zsh" {
            return "A terminal in BetterFinder is in a folder on it. Go to another folder there, and try again."
        }
        guard let name = NSRunningApplication(processIdentifier: id)?.localizedName ?? processName else {
            return "Another program is using it. Close what's open on it, and try again."
        }
        return "“\(name)” is using it. Close what it has open there, and try again."
    }

    private struct Mount {
        let path: String
        /// Such as "/dev/disk4s1", or an address for a server.
        let source: String
        let isHidden: Bool
    }

    /// Doesn't ask the disks themselves, since a server that's gone wouldn't answer.
    private static func mounts() -> [Mount] {
        var entries = Array(repeating: statfs(), count: Int(max(0, getfsstat(nil, 0, MNT_NOWAIT))) + 8)
        let count = getfsstat(&entries, Int32(entries.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        return entries.prefix(Int(max(0, count))).map { entry in
            func text<T>(_ field: T) -> String {
                withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            }
            return Mount(path: text(entry.f_mntonname), source: text(entry.f_mntfromname), isHidden: entry.f_flags & UInt32(MNT_DONTBROWSE) != 0)
        }
    }

    private static func hasOtherVolumes(onDiskOf volume: URL) -> Bool {
        let path = volume.fullyResolvedPath, mounts = mounts()
        guard let source = mounts.first(where: { $0.path == path })?.source, let disk = physicalDisk(of: source) else { return false }
        // Hidden ones, such as Time Machine's snapshots, have no button of their own.
        return mounts.contains { $0.path != path && !$0.isHidden && physicalDisk(of: $0.source) == disk }
    }

    /// The disk that a volume is on, such as "disk4". An APFS volume is on a
    /// disk of its own, which is on a partition of the real one.
    private static func physicalDisk(of source: String) -> String? {
        guard source.hasPrefix("/dev/") else { return nil }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, String(source.dropFirst(5))))
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var parents: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(media, kIOServicePlane, IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively), &parents) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parents) }
        var disk: String?
        while case let parent = IOIteratorNext(parents), parent != 0 {
            defer { IOObjectRelease(parent) }
            guard IOObjectConformsTo(parent, "IOMedia") != 0,
                  let name = IORegistryEntryCreateCFProperty(parent, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String else { continue }
            // The last one is the farthest up.
            disk = name
        }
        // Nothing above it if the volume takes up the whole disk.
        return disk ?? String(source.dropFirst(5))
    }
}
