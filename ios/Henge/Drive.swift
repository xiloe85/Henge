import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A file outside Henge's own folder — a Mac's disk on a USB drive or an SD card — that iOS only lets
/// Henge reach through a URL picked in Files. The bookmark is what survives a relaunch; the security
/// scope is held only while something is using the file.
struct DriveRef: Codable, Hashable {
    var bookmark: Data
    /// The volume's name ("USB Drive"), for the UI.
    var name: String
    /// Where the file was last seen, for the log and for showing it when the drive is away.
    var path: String
}

enum Drive {
    /// A bookmark for a URL the document picker returned, made while its scope is open.
    /// `named` overrides the volume's name when the URL is a file inside a picked folder.
    static func ref(for url: URL, named name: String? = nil) -> DriveRef? {
        #if canImport(Darwin)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return nil
        }
        return DriveRef(bookmark: data, name: name ?? volumeName(url) ?? url.lastPathComponent, path: url.path)
        #else
        return nil // bookmarks and security scopes are iOS's; the copy can be tried on a Mac's command line
        #endif
    }

    static func resolve(_ ref: DriveRef) -> URL? {
        #if canImport(Darwin)
        var stale = false
        return try? URL(resolvingBookmarkData: ref.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        #else
        return URL(fileURLWithPath: ref.path)
        #endif
    }

    /// The drive's name: iOS mounts external volumes under /Volumes. Falls back to the last component.
    static func volumeName(_ url: URL) -> String? {
        let parts = url.standardizedFileURL.pathComponents
        if let i = parts.firstIndex(of: "Volumes"), i + 1 < parts.count { return parts[i + 1] }
        return url.lastPathComponent.isEmpty ? nil : url.lastPathComponent
    }

    static func freeSpace(_ url: URL) -> Int64 {
        #if canImport(Darwin)
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        #else
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity.map(Int64.init) ?? 0
        #endif
    }

    /// APFS keeps the 64 GB disk sparse (~26 GB once macOS is on it); exFAT, FAT and HFS+ make it the full 64 GB.
    static func supportsSparseFiles(_ url: URL) -> Bool {
        #if canImport(Darwin)
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return false }
        let type = withUnsafePointer(to: &fs.f_fstypename) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
        }
        return type == "apfs"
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

/// An open security scope: the engine reads and writes the disk by path, so the scope has to stay open
/// for as long as it has the file open.
final class DriveLease {
    let url: URL
    private var holding = false

    init(url: URL) {
        self.url = url
        #if canImport(Darwin)
        holding = url.startAccessingSecurityScopedResource()
        #endif
    }

    /// nil when the bookmark cannot be resolved or the file is not there (the drive is away).
    init?(ref: DriveRef, mustExist: Bool = true) {
        guard let url = Drive.resolve(ref) else { return nil }
        if mustExist && !FileManager.default.fileExists(atPath: url.path) { return nil }
        self.url = url
        #if canImport(Darwin)
        holding = url.startAccessingSecurityScopedResource()
        #endif
    }

    func release() {
        guard holding else { return }
        holding = false
        #if canImport(Darwin)
        url.stopAccessingSecurityScopedResource()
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
