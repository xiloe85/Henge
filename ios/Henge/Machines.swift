import Foundation
import UIKit

/// A Mac made on the Mac (HengeVM or Henge) and brought over: its boot ROM,
/// disk and auxiliary storage, and the identity it was installed with.
struct VirtualMac: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var ecid: UInt64
    var seed: UInt64
    var ramMB: Int
    var diskBytes: Int64
    var added = Date()
    var osName: String?
    var lastUsed: Date?
    /// The size macOS is told its screen is. Macs made before this was a choice have none: 16:9.
    var screenWidth: Int?
    var screenHeight: Int?
    /// m4 fork: the iPad's own panel at Retina density. On by default on iPad, for Macs that never chose.
    var retina: Bool?
    /// About This Mac reports the device Henge runs on (its name and chip) instead of the
    /// virtual Mac. nil/false: the vmapple identity. Applied at the next boot.
    var reportHostIdentity: Bool?
    /// With reportHostIdentity: also report the device's model identifier (hw.model).
    /// Experimental — it may bring the device's icon, and may confuse macOS.
    var reportHostModelID: Bool?
    var isRetina: Bool { Device.isPad && (retina ?? false) }
    var screen: (width: Int, height: Int) { isRetina ? Device.retinaScreen : (screenWidth ?? 1920, screenHeight ?? 1080) }
    var aspect: CGFloat { CGFloat(screen.width) / CGFloat(screen.height) }

    var directory: URL { Machines.directory(for: id) }
    var rom: URL { directory.appendingPathComponent("AVPBooter.vmapple2.bin") }
    /// The disk kept on a drive outside Henge's folder (a USB drive or an SD card). nil: beside the
    /// machine, on this device.
    var diskDrive: DriveRef?

    var disk: URL {
        if let ref = diskDrive, let url = Drive.url(ref) { return url }
        return directory.appendingPathComponent("disk.img")
    }
    var aux: URL { directory.appendingPathComponent("auxiliary.bin") }

    /// False when the disk is on a drive that is not plugged in, or whose bookmark no longer resolves.
    var driveConnected: Bool {
        guard let ref = diskDrive else { return true }
        // A file on a drive cannot even be looked at without the scope open, so the lease is the check.
        guard let lease = DriveLease(ref: ref) else { return false }
        lease.release()
        return true
    }
    var driveName: String? { diskDrive?.name }
}

/// How much RAM a Mac gets. The engine first asks the kernel to leave it out of Henge's footprint,
/// which is allowed once a debugger has attached (how JIT is turned on). If that is refused it uses
/// a file beside the disk: iOS's memory limit does not count a mapped file's pages either.
enum GuestMemory {
    /// Points the engine at the file (it is unlinked as soon as it is open) and returns the size that fits.
    static func prepare(_ mac: VirtualMac) -> UInt64 {
        let file = mac.directory.appendingPathComponent("ram.tmp")
        setenv("HV_RAM_FILE", file.path, 1)
        let free = (try? mac.directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        let room = free > 0 ? UInt64(max(free - (2 << 30), 0)) >> 20 : UInt64.max
        let reach = henge_largest_mapping_mb()
        let ram = min(UInt64(mac.ramMB), room, reach > 512 ? reach - 512 : 0) / 512 * 512
        HengeLog.log("session", "guest RAM \(ram) MB (asked \(mac.ramMB), disk room \(room), largest mapping \(reach))")
        return ram
    }
}

/// machine.json in an exported folder (tools/export_ios.sh writes it).
private struct MachineFile: Codable {
    var name: String?
    var ecid: UInt64
    var seed: UInt64?
    var ramMB: Int?
}

@MainActor
final class Machines: ObservableObject {
    static let shared = Machines()

    @Published private(set) var all: [VirtualMac] = []
    @Published private(set) var importing: String?
    @Published var lastError: String?

    /// The files an exported machine folder holds; its disk is disk.img, or disk.img.hvsparse (tools/export_ios.sh packs it).
    static let required = ["AVPBooter.vmapple2.bin", "auxiliary.bin", "machine.json"]
    static let packedDisk = "disk.img.hvsparse"

    nonisolated static func hasDisk(_ folder: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent("disk.img").path)
            || fm.fileExists(atPath: folder.appendingPathComponent(packedDisk).path)
    }

    @Published private(set) var unpacked: Double = 0
    /// While a Mac's disk is being copied to or from a drive: its name, and how far along.
    @Published private(set) var movingDisk: String?
    @Published private(set) var moved: Double = 0
    /// While a Mac is being exported: its name and how far along.
    @Published private(set) var exporting: String?
    @Published private(set) var exported: Double = 0
    /// The last finished export, ready to be moved out of Henge.
    @Published var lastExport: URL?

    private init() {
        load()
        removeLeftovers()
    }

    /// The file the installer puts in a machine's folder once macOS is on its disk (it holds the release's name).
    nonisolated static let installedMarker = "installed"

    /// Machine folders nothing refers to (an install cut short by a crash or by quitting): their disks take real space.
    /// A folder whose install finished (Henge stopped before it was listed) is listed again instead, and nothing is
    /// removed when the list itself could not be read: every Mac would look unreferenced.
    /// Downloads by builds before 0.3 kept a stopped download in the system's temporary files, where nothing could resume
    /// or delete it (#58): those go. Downloads now stay in Restore images as .part files and go on from there.
    private func removeOldTemporaryDownloads() {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: tmp.path) else { return }
        for name in names where name.hasPrefix("CFNetworkDownload_") && name.hasSuffix(".tmp") {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    private func removeLeftovers() {
        removeOldTemporaryDownloads()
        if listUnreadable {
            HengeLog.log("machines", "the list of Macs could not be read: no machine folder is removed")
            return
        }
        let known = Set(all.map(\.id))
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            guard let id = UUID(uuidString: item.lastPathComponent), !known.contains(id) else { continue }
            let marker = item.appendingPathComponent(Self.installedMarker)
            if fm.fileExists(atPath: marker.path), let data = try? Data(contentsOf: item.appendingPathComponent("machine.json")),
               let info = try? JSONDecoder().decode(MachineFile.self, from: data),
               fm.fileExists(atPath: item.appendingPathComponent("disk.img").path) {
                var mac = VirtualMac(id: id, name: info.name ?? "Mac", ecid: info.ecid, seed: info.seed ?? 0,
                                     ramMB: info.ramMB ?? Device.suggestedRAMGB * 1024, diskBytes: 64 << 30)
                let os = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                mac.osName = os.isEmpty ? nil : os
                (mac.screenWidth, mac.screenHeight) = Device.fittingScreen
                all.append(mac)
                save()
                try? fm.removeItem(at: item.appendingPathComponent("restore"))
                HengeLog.log("machines", "\(mac.name) finished installing but was not listed: listed again")
                continue
            }
            HengeLog.log("machines", "removing the unfinished machine \(id)")
            try? fm.removeItem(at: item)
        }
    }

    nonisolated static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Machines", isDirectory: true)
    }
    nonisolated static func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    /// Where Finder file sharing puts what the user drops on Henge.
    nonisolated static var inbox: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    /// Folders dropped into Henge's Documents over Finder (or the Files app) that look like
    /// an exported machine are moved in. A move, not a copy: a disk image is tens of gigabytes.
    func collectImports() {
        Task { await collect() }
    }

    private func collect() async {
        guard importing == nil, let items = try? FileManager.default.contentsOfDirectory(at: Self.inbox, includingPropertiesForKeys: nil) else { return }
        for folder in items where Self.hasDisk(folder) && Self.required.allSatisfy({ FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) {
            await adopt(folder, move: true)
        }
    }

    /// A folder chosen in the Files picker: copied (it may be on another volume).
    func importFolder(_ folder: URL) {
        Task {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            await adopt(folder, move: false)
        }
    }

    private func adopt(_ folder: URL, move: Bool) async {
        do {
            let data = try Data(contentsOf: folder.appendingPathComponent("machine.json"))
            let info = try JSONDecoder().decode(MachineFile.self, from: data)
            let missing = Self.required.filter { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
            guard missing.isEmpty, Self.hasDisk(folder) else { throw message("The folder is missing \((missing + (Self.hasDisk(folder) ? [] : ["disk.img"])).joined(separator: ", ")).") }
            var mac = VirtualMac(name: info.name ?? folder.lastPathComponent, ecid: info.ecid, seed: info.seed ?? 0,
                                 ramMB: info.ramMB ?? 2048, diskBytes: 0)
            importing = mac.name
            unpacked = 0
            let dest = mac.directory
            let fm = FileManager.default
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            excludeFromBackup()
            for name in ["AVPBooter.vmapple2.bin", "auxiliary.bin", "machine.json", "disk.img"] {
                let from = folder.appendingPathComponent(name)
                guard fm.fileExists(atPath: from.path) else { continue }
                if move { try fm.moveItem(at: from, to: dest.appendingPathComponent(name)) }
                else { try fm.copyItem(at: from, to: dest.appendingPathComponent(name)) }
            }
            let packed = folder.appendingPathComponent(Self.packedDisk)
            if fm.fileExists(atPath: packed.path) {
                // Off the main thread: unpacking tens of gigabytes takes minutes.
                let target = mac.disk.path, source = packed.path
                let ok = await Task.detached { () -> Bool in
                    hv_sparse_unpack(source, target, { done, total, _ in
                        let fraction = Double(done) / Double(max(total, 1))
                        Task { @MainActor in Machines.shared.unpacked = fraction }
                    }, nil) == 0
                }.value
                guard ok else { try? fm.removeItem(at: dest); throw message("The packed disk could not be unpacked (not enough space?).") }
                if move { try? fm.removeItem(at: packed) }
            }
            if move { try? fm.removeItem(at: folder) }
            mac.diskBytes = (try? fm.attributesOfItem(atPath: mac.disk.path)[.size] as? Int64) ?? 0
            all.append(mac)
            save()
            HengeLog.log("machines", "imported \(mac.name) (ECID \(mac.ecid), \(mac.diskBytes >> 30) GB disk)")
        } catch {
            lastError = error.localizedDescription
            HengeLog.log("machines", "import of \(folder.lastPathComponent) failed: \(error.localizedDescription)")
        }
        importing = nil
    }

    /// Makes a folder "Bring in a Mac" can read back (the same files tools/export_ios.sh writes),
    /// in Documents/Exports, which the Files app can reach. Deleting Henge deletes that folder too,
    /// so it has to be moved out of Henge before a reinstall that replaces the app's data.
    func export(_ mac: VirtualMac) {
        guard exporting == nil, importing == nil else { return }
        exporting = mac.name
        exported = 0
        lastExport = nil
        lastError = nil
        UIApplication.shared.isIdleTimerDisabled = true // a locked screen would suspend the app mid-way
        Task {
            defer {
                exporting = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
            do { lastExport = try await writeExport(mac) } catch {
                lastError = error.localizedDescription
                HengeLog.log("machines", "export of \(mac.name) failed: \(error.localizedDescription)")
            }
        }
    }

    private func writeExport(_ mac: VirtualMac) async throws -> URL {
        // Reading a disk that is on a drive needs its scope open, as the engine does.
        let lease = mac.diskDrive.flatMap { DriveLease(ref: $0) }
        defer { lease?.release() }
        let fm = FileManager.default
        let exports = Self.inbox.appendingPathComponent("Exports", isDirectory: true)
        let safeName = mac.name.replacingOccurrences(of: "/", with: "-")
        let final = exports.appendingPathComponent(safeName, isDirectory: true)
        // Not under its final name until it is whole, so a cut-short export can't be mistaken for a Mac.
        let partial = exports.appendingPathComponent(safeName + ".partial", isDirectory: true)
        try? fm.removeItem(at: partial)
        try? fm.removeItem(at: final)
        let used = (try? mac.disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0
        let free = (try? Self.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        let needed = Int64(used) + (256 << 20)
        if free > 0 && free < needed {
            throw message("Exporting \(mac.name) needs about \(ByteText.string(UInt64(needed))) free; this \(Device.name) has \(ByteText.string(UInt64(free))). Deleting a downloaded macOS installer (Install macOS, swipe it) frees about 16 GB.")
        }
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
        do {
            try fm.copyItem(at: mac.rom, to: partial.appendingPathComponent("AVPBooter.vmapple2.bin"))
            try fm.copyItem(at: mac.aux, to: partial.appendingPathComponent("auxiliary.bin"))
            let info: [String: Any] = ["name": mac.name, "ecid": mac.ecid, "seed": mac.seed, "ramMB": mac.ramMB]
            try JSONSerialization.data(withJSONObject: info).write(to: partial.appendingPathComponent("machine.json"))
            let source = mac.disk.path, target = partial.appendingPathComponent(Self.packedDisk).path
            let ok = await Task.detached { () -> Bool in
                hv_sparse_pack_progress(source, target, { done, total, _ in
                    let fraction = Double(done) / Double(max(total, 1))
                    Task { @MainActor in Machines.shared.exported = fraction }
                }, nil) == 0
            }.value
            guard ok else { throw message("The disk could not be written (not enough space?).") }
            try fm.moveItem(at: partial, to: final)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        HengeLog.log("machines", "exported \(mac.name) to \(final.path)")
        return final
    }

    /// A machine made here (the installer), already in its directory.
    func add(_ mac: VirtualMac) {
        all.removeAll { $0.id == mac.id }
        all.append(mac)
        save()
    }

    func update(_ mac: VirtualMac) {
        guard let i = all.firstIndex(where: { $0.id == mac.id }) else { return }
        all[i] = mac
        save()
    }

    func delete(_ id: UUID) {
        // The disk may be on a drive: deleting the machine folder would leave it there, taking ~26 GB.
        if let mac = all.first(where: { $0.id == id }), let ref = mac.diskDrive, let lease = DriveLease(ref: ref) {
            try? FileManager.default.removeItem(at: lease.url)
            lease.release()
            HengeLog.log("drive", "deleted \(mac.name)'s disk on \(ref.name)")
        }
        try? FileManager.default.removeItem(at: Self.directory(for: id))
        all.removeAll { $0.id == id }
        save()
    }

    // MARK: Disks on a drive

    /// Copies a Mac's disk onto a drive and points the Mac at it: ~26 GB read and written, not the 64 GB
    /// the file claims, because SparseCopy leaves the holes alone. The local copy is deleted after.
    func moveDisk(_ mac: VirtualMac, to folder: URL) {
        guard movingDisk == nil, mac.diskDrive == nil else { return }
        movingDisk = mac.name
        moved = 0
        lastError = nil
        UIApplication.shared.isIdleTimerDisabled = true // a locked screen would suspend the copy
        Task {
            defer {
                movingDisk = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            var target: URL?
            do {
                let fm = FileManager.default
                // A folder inside Henge's own storage is not a drive: the disk would stay on this device.
                guard !Drive.isOwnStorage(folder) else {
                    throw message(Installer.ownStorageText(folder.lastPathComponent, at: folder.path))
                }
                // A drive whose format stops at 4 GB in one file cannot hold the Mac's 64 GB disk, so say that
                // before a copy that would die at 4 GB.
                if let refusal = Installer.smallFileRefusal(folder, bytes: 64 << 30, what: "the Mac's disk") {
                    throw message(refusal)
                }
                let dir = folder.appendingPathComponent("Henge", isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let safe = mac.name.replacingOccurrences(of: "/", with: "-")
                let name = "\(safe) \(mac.id.uuidString.prefix(8)).img"
                let file = dir.appendingPathComponent(name)
                target = file
                try? fm.removeItem(at: file) // a copy cut short last time
                let source = mac.disk
                try await Task.detached {
                    try SparseCopy.copy(from: source, to: file) { done, total in
                        guard total > 0 else { return }
                        Task { @MainActor in Machines.shared.moved = min(Double(done) / Double(total), 1) }
                    }
                }.value
                guard let ref = Drive.ref(for: folder, file: "Henge/\(name)", named: Drive.volumeName(folder) ?? folder.lastPathComponent) else {
                    throw message("The drive's bookmark could not be saved. Leave the drive plugged in and try again.")
                }
                var updated = mac
                updated.diskDrive = ref
                update(updated)
                guard persisted(mac.id, onDrive: true) else {
                    update(mac) // the list could not be written: keep the Mac as it was
                    throw message("The Mac's new disk location could not be saved. Nothing was deleted from this \(Device.name).")
                }
                // Only now, with the Mac pointing at the drive: the ~26 GB comes back to this device.
                try? fm.removeItem(at: mac.directory.appendingPathComponent("disk.img"))
                HengeLog.log("drive", "moved \(mac.name)'s disk to \(file.path)")
            } catch {
                if let target { try? FileManager.default.removeItem(at: target) } // a copy cut short is no use
                lastError = error.localizedDescription
                HengeLog.log("drive", "moving \(mac.name)'s disk failed: \(error.localizedDescription)")
            }
        }
    }

    /// Copies the disk back onto this device and points the Mac at it again.
    func bringDiskHome(_ mac: VirtualMac) {
        guard movingDisk == nil, let ref = mac.diskDrive else { return }
        movingDisk = mac.name
        moved = 0
        lastError = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer {
                movingDisk = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
            guard let lease = DriveLease(ref: ref) else {
                lastError = "The drive holding \(mac.name)'s disk is not connected. Plug it in, then try again."
                return
            }
            defer { lease.release() }
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: mac.directory, withIntermediateDirectories: true)
                let local = mac.directory.appendingPathComponent("disk.img")
                let partial = mac.directory.appendingPathComponent("disk.img.partial")
                try? fm.removeItem(at: partial)
                let source = lease.url
                try await Task.detached {
                    try SparseCopy.copy(from: source, to: partial)
                }.value
                try? fm.removeItem(at: local)
                try fm.moveItem(at: partial, to: local)
                var updated = mac
                updated.diskDrive = nil
                update(updated)
                guard persisted(mac.id, onDrive: false) else {
                    update(mac) // the list could not be written: the Mac still points at the drive
                    throw message("The Mac's disk location could not be saved. The copy on the drive is untouched.")
                }
                try? fm.removeItem(at: source)
                HengeLog.log("drive", "brought \(mac.name)'s disk back to this \(Device.name)")
            } catch {
                try? FileManager.default.removeItem(at: mac.directory.appendingPathComponent("disk.img.partial"))
                lastError = error.localizedDescription
                HengeLog.log("drive", "bringing \(mac.name)'s disk back failed: \(error.localizedDescription)")
            }
        }
    }

    /// Points a Mac whose bookmark no longer resolves at the same file on a drive picked again — the drive
    /// was renamed, or iOS dropped the bookmark. What lives inside the folder is kept.
    func reconnect(_ mac: VirtualMac, to folder: URL) {
        guard let ref = mac.diskDrive else { return }
        // The disk would be inside Henge's own storage: on this device, not on a drive.
        guard !Drive.isOwnStorage(folder) else {
            lastError = Installer.ownStorageText(folder.lastPathComponent, at: folder.path)
            return
        }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        guard let fresh = Drive.ref(for: folder, file: ref.file,
                                    named: Drive.volumeName(folder) ?? folder.lastPathComponent),
              let lease = DriveLease(ref: fresh) else {
            lastError = "That folder does not hold this Mac's disk."
            return
        }
        lease.release()
        var updated = mac
        updated.diskDrive = fresh
        update(updated)
        guard persisted(mac.id, onDrive: true) else {
            update(mac)
            lastError = "The Mac's new disk location could not be saved."
            return
        }
        lastError = nil
        HengeLog.log("drive", "reconnected \(mac.name)'s disk on \(fresh.name)")
    }

    private var listURL: URL { Self.root.appendingPathComponent("machines.json") }

    /// True when the list on disk now says what was asked for. save() only tries, and a Mac whose disk has
    /// just been moved must not lose its new location (or its old file) over a write that did not land.
    private func persisted(_ id: UUID, onDrive: Bool) -> Bool {
        guard let data = try? Data(contentsOf: listURL),
              let list = try? JSONDecoder().decode([VirtualMac].self, from: data),
              let mac = list.first(where: { $0.id == id }) else { return false }
        return (mac.diskDrive != nil) == onDrive
    }

    /// Disk images are tens of gigabytes: keep them out of iCloud and computer backups.
    private func excludeFromBackup() { Self.excludeFromBackup(Self.root) }

    nonisolated static func excludeFromBackup(_ dir: URL) {
        var url = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// machines.json is there but did not decode (damaged, or written by a newer Henge).
    private var listUnreadable = false

    private func load() {
        guard let data = try? Data(contentsOf: listURL) else { return }
        guard let list = try? JSONDecoder().decode([VirtualMac].self, from: data) else {
            listUnreadable = true
            HengeLog.log("machines", "machines.json (\(data.count) bytes) could not be read")
            return
        }
        // A Mac whose disk is on a drive stays listed when the drive is away (it is shown as not connected);
        // one whose disk is gone from this device, with no drive to explain it, is not.
        all = list.filter { $0.diskDrive != nil || FileManager.default.fileExists(atPath: $0.disk.path) }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        excludeFromBackup()
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: listURL, options: .atomic) }
    }

    private func message(_ text: String) -> NSError {
        NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
