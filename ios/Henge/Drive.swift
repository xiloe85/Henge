import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A folder outside Henge's own container that iOS only lets Henge reach through a URL picked in Files:
/// the drive root, with what was put inside it. iOS attaches the security scope to the picked folder, not
/// to files made inside it, so the bookmark is the folder's and the disk is a path relative to it.
struct DriveRef: Codable, Hashable {
    var bookmark: Data
    /// The volume's name ("USB Drive"), for the UI.
    var name: String
    /// The folder's path when it was picked, for the log and for showing it when the drive is away.
    var path: String
    /// What lives inside the folder: "Henge/Mac 1A2B3C4D.img", "Restore images", or nil for the folder itself.
    var file: String?
}

enum Drive {
    /// A bookmark for the folder the document picker returned, made while its scope is open.
    static func ref(for folder: URL, file: String? = nil, named name: String? = nil) -> DriveRef? {
        #if canImport(Darwin)
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        guard let data = try? folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return nil
        }
        return DriveRef(bookmark: data, name: name ?? volumeName(folder) ?? folder.lastPathComponent, path: folder.path, file: file)
        #else
        return nil // bookmarks and security scopes are iOS's
        #endif
    }

    /// The folder, resolved. The scope is not open: use DriveLease for anything that touches the files.
    static func resolve(_ ref: DriveRef) -> URL? {
        #if canImport(Darwin)
        var stale = false
        return try? URL(resolvingBookmarkData: ref.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        #else
        return URL(fileURLWithPath: ref.path)
        #endif
    }

    /// The folder with what lives inside it, resolved (the scope is not open).
    static func url(_ ref: DriveRef) -> URL? {
        guard let base = resolve(ref) else { return nil }
        guard let file = ref.file, !file.isEmpty else { return base }
        return base.appendingPathComponent(file)
    }

    /// The drive's name: iOS mounts external volumes under /Volumes. Falls back to the folder's name.
    static func volumeName(_ url: URL) -> String? {
        let parts = url.standardizedFileURL.pathComponents
        if let i = parts.firstIndex(of: "Volumes"), i + 1 < parts.count { return parts[i + 1] }
        return url.lastPathComponent.isEmpty ? nil : url.lastPathComponent
    }

    /// Whether two URLs are on one volume: by its mount point (/Volumes/<name>), else by the first path component.
    static func sameDrive(_ a: URL, _ b: URL) -> Bool {
        let pa = a.standardizedFileURL.pathComponents
        let pb = b.standardizedFileURL.pathComponents
        func mount(_ parts: [String]) -> [String]? {
            guard let i = parts.firstIndex(of: "Volumes"), i + 1 < parts.count else { return nil }
            return Array(parts[0...i + 1])
        }
        if let va = mount(pa), let vb = mount(pb) { return va == vb }
        return pa.count > 1 && pb.count > 1 && pa[1] == pb[1]
    }

    /// Whether a folder is inside an app's own data container. No drive is: whatever is kept there stays on the
    /// phone, whatever the row says, and iOS may empty it out from under a download that is running. A folder
    /// picked in Files resolves under Containers/Shared (the document provider's storage), never Containers/Data.
    static func isOwnStorage(_ url: URL) -> Bool {
        isOwnStoragePath(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    /// The same for a path saved when a folder was picked: iOS removes the copies it made in the Inbox, so the
    /// path may no longer exist and cannot be resolved first.
    static func isOwnStorage(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return isOwnStoragePath(URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path)
    }

    private static func isOwnStoragePath(_ path: String) -> Bool {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().standardizedFileURL.path
        if path == home || path.hasPrefix(home + "/") { return true }
        return path.contains("/Containers/Data/Application/")
    }

    /// Whether Henge is running as a guest of LiveContainer. LiveContainer sets LC_HOME_PATH to a home inside its
    /// own Documents/Data/Application tree, and its file picker fix can then turn a pick into a copy in Henge's
    /// Inbox, which is why a folder from a drive can arrive inside Henge's own storage.
    static var isInLiveContainer: Bool {
        getenv("LC_HOME_PATH") != nil || NSHomeDirectory().contains("/Documents/Data/Application/")
    }

    /// Bytes free on the volume holding `url`: the room iOS says is available for important usage, else the
    /// plain available capacity, else what statfs() counts. 0 only when none of them answers.
    static func freeSpace(_ url: URL) -> Int64 {
        #if canImport(Darwin)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                          .volumeAvailableCapacityKey]) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
            if let plain = values.volumeAvailableCapacity, plain > 0 { return Int64(plain) }
        }
        var fs = statfs()
        if statfs(url.path, &fs) == 0, fs.f_bsize > 0, fs.f_bavail > 0 {
            return Int64(fs.f_bavail) * Int64(fs.f_bsize)
        }
        return 0
        #else
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity.map(Int64.init) ?? 0
        #endif
    }

    /// The mounted filesystem's type at `url`, lowercased ("apfs", "exfat", "msdos" for FAT32): nil when it
    /// cannot be read. External drives on iOS are mounted through LIFS, so there this says "lifs" and not the
    /// drive's own format: the volume capabilities and resource values are what say that.
    static func fileSystemType(_ url: URL) -> String? {
        #if canImport(Darwin)
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return nil }
        let type = withUnsafePointer(to: &fs.f_fstypename) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
        }
        return type.lowercased()
        #else
        return nil
        #endif
    }

    /// The largest single file the volume holding `url` accepts, in bytes, or nil when it does not say. A
    /// FAT32 drive answers 4 GiB - 1 byte, which is under every restore image (12-25 GB) and under the Mac's
    /// 64 GB disk, so a pick can say so at once instead of a download stopping at 4 GB.
    static func maxFileSize(_ url: URL) -> Int64? {
        #if canImport(Darwin)
        // The documented question first: the volume's own answer, which iOS gives for the drive's own format.
        if let values = try? url.resourceValues(forKeys: [.volumeMaximumFileSizeKey]),
           let max = values.volumeMaximumFileSize, max > 0 {
            return Int64(max)
        }
        // LIFS answers volume capabilities for the drive's own format: without the "files over 4 GB" capability
        // no restore image and no 64 GB disk fits, whatever statfs() calls the mount.
        if let caps = volumeCapabilities(url), caps.valid.0 & UInt32(VOL_CAP_FMT_2TB_FILESIZE) != 0,
           caps.capabilities.0 & UInt32(VOL_CAP_FMT_2TB_FILESIZE) == 0 {
            return (4 << 30) - 1
        }
        // A locally mounted FAT volume names its format in statfs(): "msdos" is FAT32.
        if ["msdos", "vfat", "fat32", "fat"].contains(fileSystemType(url) ?? "") {
            return (4 << 30) - 1
        }
        return nil
        #else
        return nil
        #endif
    }

    #if canImport(Darwin)
    /// getattrlist's reply to ATTR_VOL_CAPABILITIES alone: a length, then the capability sets.
    private struct VolumeCapabilities {
        var length: UInt32 = 0
        var caps = vol_capabilities_attr_t()
    }

    /// The format capabilities the volume holding `url` answers for, or nil. Volume attributes are only answered
    /// for the volume's root, so the mount point statfs() names is what is asked.
    private static func volumeCapabilities(_ url: URL) -> vol_capabilities_attr_t? {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return nil }
        let capacity = MemoryLayout.size(ofValue: fs.f_mntonname)
        let mount = withUnsafePointer(to: &fs.f_mntonname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
        }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var reply = VolumeCapabilities()
        guard getattrlist(mount, &request, &reply, MemoryLayout<VolumeCapabilities>.size, 0) == 0 else { return nil }
        return reply.caps
    }
    #endif

    /// Whether the volume at `url` keeps sparse files: APFS does, exFAT and FAT do not, so the 64 GB disk takes
    /// room for its holes there. iOS mounts external drives through LIFS, so the volume's own capability answers
    /// for the drive's format where statfs() only names the mount.
    static func supportsSparseFiles(_ url: URL) -> Bool {
        #if canImport(Darwin)
        if let values = try? url.resourceValues(forKeys: [.volumeSupportsSparseFilesKey]),
           let sparse = values.volumeSupportsSparseFiles {
            return sparse
        }
        return fileSystemType(url) == "apfs"
        #else
        return true
        #endif
    }

    static func failure(_ what: String, _ code: Int32 = errno) -> NSError {
        let reason = String(cString: strerror(code))
        return NSError(domain: "HengeDrive", code: Int(code),
                       userInfo: [NSLocalizedDescriptionKey: "\(what): \(reason)"])
    }
}

/// An open security scope: it belongs to the folder the picker returned, and the engine reads and writes the
/// disk by path, so the scope has to stay open for as long as the engine has the file open. The scope is
/// opened before anything is stat'ed: an external file cannot even be looked at without it.
final class DriveLease {
    /// The picked folder, whose scope is open.
    let base: URL
    /// What is being used inside it: the disk, the restore folder, or the folder itself.
    let url: URL
    private var holding = false

    /// nil when the bookmark cannot be resolved or the file is not there (the drive is away).
    init?(ref: DriveRef, mustExist: Bool = true) {
        guard let base = Drive.resolve(ref) else { return nil }
        self.base = base
        url = ref.file.map { base.appendingPathComponent($0) } ?? base
        #if canImport(Darwin)
        holding = base.startAccessingSecurityScopedResource()
        #endif
        if mustExist && !FileManager.default.fileExists(atPath: url.path) {
            release()
            return nil
        }
    }

    /// Whether iOS gave Henge this folder's security scope. False for a folder in Henge's own storage, and for a
    /// pick that arrived as a copy iOS made in the app's container — what the log line for a pick says.
    var holdsScope: Bool { holding }

    func release() {
        guard holding else { return }
        holding = false
        #if canImport(Darwin)
        base.stopAccessingSecurityScopedResource()
        #endif
    }

    deinit { release() }
}

/// Copies a disk image without its holes. Finder's copy, and a plain read-and-write loop, move every byte
/// of a 64 GB sparse file; SEEK_DATA/SEEK_HOLE move the ~26 GB macOS has written and leave the rest a hole.
enum SparseCopy {
    // Darwin and Linux number these the other way round, and Swift does not import the C macros on Linux.
    #if os(Linux)
    private static let whenData: Int32 = 3
    private static let whenHole: Int32 = 4
    #else
    private static let whenData = SEEK_DATA
    private static let whenHole = SEEK_HOLE
    #endif

    /// The destination is left the full logical size, so the engine sees the same disk.
    static func copy(from source: URL, to destination: URL,
                     progress: (Int64, Int64) -> Void = { _, _ in }) throws {
        let sfd = open(source.path, O_RDONLY)
        guard sfd >= 0 else { throw Drive.failure("Cannot open \(source.lastPathComponent)") }
        defer { close(sfd) }
        let dfd = open(destination.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard dfd >= 0 else { throw Drive.failure("Cannot create \(destination.lastPathComponent)") }
        defer { close(dfd) }

        let end = lseek(sfd, 0, Int32(SEEK_END))
        guard end >= 0 else { throw Drive.failure("Cannot read \(source.lastPathComponent)") }
        let size = Int64(end)
        // The bytes that are really there, walked first: it is the only total that is right on every
        // filesystem (URLResourceValues' allocated size is not, on some), and it is only metadata.
        var total: Int64 = 0
        walk(sfd, size: size) { start, stop in total += stop - start }
        var done: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 4 << 20)
        try walk(sfd, size: size) { start, stop in
            try copyRange(sfd, dfd, start, stop, buffer: &buffer) { copied in
                done += copied
                progress(done, total)
            }
        }

        guard ftruncate(dfd, off_t(size)) == 0 else { throw Drive.failure("Cannot size \(destination.lastPathComponent)") }
        fsync(dfd)
    }

    /// Every run of bytes a file holds, in order. A filesystem without holes (or without SEEK_DATA) hands
    /// back the whole file as one run.
    private static func walk(_ fd: Int32, size: Int64, _ body: (Int64, Int64) throws -> Void) rethrows {
        var offset: Int64 = 0
        var holes = true
        while offset < size {
            var start = offset
            var stop = size
            if holes {
                let data = Int64(lseek(fd, off_t(offset), Self.whenData))
                if data < 0 {
                    if errno == ENXIO { return } // only holes left
                    holes = false               // no SEEK_DATA here: copy the rest as it is
                    continue
                }
                if data > offset { offset = data }
                let hole = Int64(lseek(fd, off_t(offset), Self.whenHole))
                start = offset
                stop = hole > start ? min(hole, size) : size
                offset = stop
            } else {
                offset = size
            }
            try body(start, stop)
        }
    }

    private static func copyRange(_ sfd: Int32, _ dfd: Int32, _ start: Int64, _ end: Int64,
                                  buffer: inout [UInt8], copied: (Int64) -> Void) throws {
        var offset = start
        while offset < end {
            let want = Int(min(Int64(buffer.count), end - offset))
            let read = buffer.withUnsafeMutableBytes { pread(sfd, $0.baseAddress, want, off_t(offset)) }
            if read < 0 { throw Drive.failure("Cannot read the disk") }
            if read == 0 { break }
            var written = 0
            while written < read {
                let n = buffer.withUnsafeBytes { bytes in
                    pwrite(dfd, bytes.baseAddress!.advanced(by: written), read - written, off_t(offset + Int64(written)))
                }
                if n <= 0 { throw Drive.failure("Cannot write the disk") }
                written += n
            }
            offset += Int64(read)
            copied(Int64(read))
        }
    }
}
