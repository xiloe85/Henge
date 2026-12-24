import Foundation
import UIKit

/// A macOS restore image Apple publishes for virtual Macs (VirtualMac2,1).
struct MacOSRelease: Identifiable, Hashable {
    let id: String        // build
    let name: String
    let url: URL
    let bytes: Int64
    let note: String
    /// Room the new Mac takes once installed and set up, with a margin for its first updates and caches
    /// (installed and set up on the Mac in phone mode: Sonoma 21 GB, Ventura 19 GB).
    var macBytes: Int64 = 24 << 30

    /// The builds offered, oldest first. Apple's catalog (mesu.apple.com) only lists the newest;
    /// these are the same images from Apple's CDN, and Apple still signs them for virtual Macs.
    static let all: [MacOSRelease] = [
        /* macOS Monterey 12.6 (21G115, 2022FallFCS/fullrestores/012-40537/0EC7C669-13E9-49FB-BD64-9EECC1D174B2) installs and boots,
           but its GPU driver (protocol 0x1f) never starts WindowServer's GPU work under Henge yet: not offered until it does. */
        MacOSRelease(id: "22G120", name: "macOS Ventura 13.6",
                     url: URL(string: "https://updates.cdn-apple.com/2023FallFCS/fullrestores/042-55833/C0830847-A2F8-458F-B680-967991820931/UniversalMac_13.6_22G120_Restore.ipsw")!,
                     bytes: 12_297 << 20, note: "The smallest download (and about 35 GB in all), for devices short on storage.", macBytes: 23 << 30),
        MacOSRelease(id: "23G93", name: "macOS Sonoma 14.6.1",
                     url: URL(string: "https://updates.cdn-apple.com/2024SummerFCS/fullrestores/062-52859/932E0A8F-6644-4759-82DA-F8FA8DEA806A/UniversalMac_14.6.1_23G93_Restore.ipsw")!,
                     bytes: 14_106 << 20, note: "A smaller download than Sequoia (and about 40 GB in all).", macBytes: 26 << 30),
        MacOSRelease(id: "24G90", name: "macOS Sequoia 15.6.1",
                     url: URL(string: "https://updates.cdn-apple.com/2025SummerFCS/fullrestores/093-10809/CFD6DD38-DAF0-40DA-854F-31AAD1294C6F/UniversalMac_15.6.1_24G90_Restore.ipsw")!,
                     bytes: 16_035 << 20, note: "Recommended: the version Henge is tested with."),
        MacOSRelease(id: "25G83", name: "macOS Tahoe 26.6.2",
                     url: URL(string: "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75212/A2A24B94-1FC1-45A3-93F7-C51B02AF1F4D/UniversalMac_26.6.2_25G83_Restore.ipsw")!,
                     bytes: 18_856 << 20, note: "Installs and runs on iPhone. Its first setup is slow: creating the account can take 10 minutes."),
        MacOSRelease(id: "26B123", name: "macOS 27.2",
                     url: URL(string: "https://updates.cdn-apple.com/2026FallFCS/c9671975-52db-4fb5-9af2-00217169ba8d/UniversalMac_27.2_26B123_Restore.ipsw")!,
                     bytes: 24_409 << 20, note: "The newest. Installs and runs on iPhone, but it's the slowest here, and Safari's pages may stay blank."),
    ]

    /// Selected in the Install tab when nothing is downloaded yet: the one Henge is tested with most.
    static let recommended = all.first { $0.id == "24G90" } ?? all[0]
}

/// The drive the macOS download goes to, kept across launches (nil: this device).
private let downloadDriveKey = "henge.download.drive"

/// The drive the Mac's disk goes to, kept across launches too (nil: this device). A choice that only
/// lived in the Install view was lost when Henge was reopened, and the install then asked the phone
/// for the whole disk again.
private let installDriveKey = "henge.install.drive"

/// Downloads a restore image and installs it on a new virtual Mac, on the
/// iPhone: the machine boots its ROM in DFU mode and the restore runs over its
/// USB port, as Virtualization.framework's installer does on a Mac.
@MainActor
final class Installer: NSObject, ObservableObject {
    static let shared = Installer()

    enum Phase: Equatable {
        case idle
        case checking
        case downloading
        case preparing
        case installing
        case done(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var received: Int64 = 0
    @Published private(set) var expected: Int64 = 0
    @Published private(set) var step: Int = 0
    @Published private(set) var stepProgress: Double = 0
    @Published private(set) var machineName = ""
    /// Where this run is putting the download and the Mac's disk, for the progress screen.
    @Published private(set) var place = ""
    /// Set once the restore's virtual machine starts: the engine allows one Mac per launch, so only a failure
    /// after this point needs Henge quit and opened again.
    @Published private(set) var startedMac = false

    /* Background time, so a moment out of the foreground (a notification, iPhone Mirroring reconnecting)
       does not suspend the restore at once; iOS gives about 30 s. */
    private var grace = UIBackgroundTaskIdentifier.invalid

    var busy: Bool {
        switch phase {
        case .checking, .downloading, .preparing, .installing: return true
        default: return false
        }
    }

    nonisolated static var imageDirectory: URL {
        if let ref = downloadDrive {
            let folder = Drive.resolve(ref)?.appendingPathComponent(ref.file ?? "Restore images")
            // Set but away: never this device's folder, or a download would quietly split in two.
            return folder ?? URL(fileURLWithPath: "/dev/null/henge-drive-away")
        }
        return Machines.root.appendingPathComponent("Restore images", isDirectory: true)
    }
    nonisolated static func imagePath(_ r: MacOSRelease) -> URL { imageDirectory.appendingPathComponent("\(r.id).ipsw") }

    /// This device's own Restore images folder: where a download went before a drive was picked for it.
    nonisolated static var phoneImageDirectory: URL { Machines.root.appendingPathComponent("Restore images", isDirectory: true) }

    /// A whole image for `r` and where it is: the chosen download folder first, then this device's, so that
    /// picking a drive cannot hide a 12-24 GB download made earlier and start it again. nil when there is none
    /// (the listed sizes are rounded), or when the drive holding it is away.
    static func downloadedImage(_ r: MacOSRelease) -> (url: URL, bytes: Int64)? {
        // The drive's folder need not exist yet: no folder, no download.
        let lease = downloadDrive.flatMap { DriveLease(ref: $0, mustExist: false) }
        defer { lease?.release() }
        if downloadDrive != nil && lease == nil { return nil }
        let here = imagePath(r)
        if let bytes = fileSize(here), bytes > r.bytes / 2 { return (here, bytes) }
        guard downloadDrive != nil else { return nil }
        let phone = phoneImageDirectory.appendingPathComponent("\(r.id).ipsw")
        if let bytes = fileSize(phone), bytes > r.bytes / 2 { return (phone, bytes) }
        return nil
    }

    static func haveImage(_ r: MacOSRelease) -> Bool { downloadedImage(r) != nil }

    /// Whether the image an install would use is on this device even though the download goes to a drive.
    static func imageIsOnPhone(_ r: MacOSRelease) -> Bool {
        guard downloadDrive != nil, let image = downloadedImage(r) else { return false }
        return image.url.deletingLastPathComponent().standardizedFileURL == phoneImageDirectory.standardizedFileURL
    }

    static func deleteImage(_ r: MacOSRelease) {
        let lease = downloadDrive.flatMap { DriveLease(ref: $0, mustExist: false) }
        defer { lease?.release() }
        if downloadDrive == nil || lease != nil {
            try? FileManager.default.removeItem(at: imagePath(r))
            try? FileManager.default.removeItem(at: partPath(r))
            // A move to the drive that was cut short.
            try? FileManager.default.removeItem(at: imagePath(r).appendingPathExtension("moving"))
        }
        if downloadDrive != nil { // a copy this device downloaded before a drive was picked for the download
            try? FileManager.default.removeItem(at: phoneImageDirectory.appendingPathComponent("\(r.id).ipsw"))
            try? FileManager.default.removeItem(at: phoneImageDirectory.appendingPathComponent("\(r.id).ipsw.part"))
        }
    }
    /// Where a download in progress (or stopped partway) is kept: the chosen folder, always.
    nonisolated static func partPath(_ r: MacOSRelease) -> URL { imageDirectory.appendingPathComponent("\(r.id).ipsw.part") }
    /// Bytes of a download that stopped partway in the chosen folder, or nil.
    static func partSize(_ r: MacOSRelease) -> Int64? {
        let lease = downloadDrive.flatMap { DriveLease(ref: $0, mustExist: false) }
        defer { lease?.release() }
        if downloadDrive != nil && lease == nil { return nil }
        let n = RangedDownload.size(of: partPath(r))
        return n > 0 ? n : nil
    }

    /// Bytes of a stopped download left on this device by an earlier choice of destination. It is not in the
    /// folder downloads go to now, so it is never continued, but it takes real space until it is deleted.
    static func strayPartSize(_ r: MacOSRelease) -> Int64? {
        guard downloadDrive != nil else { return nil }
        let n = RangedDownload.size(of: phoneImageDirectory.appendingPathComponent("\(r.id).ipsw.part"))
        return n > 0 ? n : nil
    }

    private static func fileSize(_ url: URL) -> Int64? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        return Int64(size)
    }

    /// The drive the macOS download goes to. nil: this device. Changing it does not move a download already
    /// made (downloadedImage() still finds a whole one on this device and uses it); a new one starts in the new
    /// folder.
    nonisolated static var downloadDrive: DriveRef? {
        get {
            guard let data = UserDefaults.standard.data(forKey: downloadDriveKey) else { return nil }
            return try? JSONDecoder().decode(DriveRef.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: downloadDriveKey)
            } else {
                UserDefaults.standard.removeObject(forKey: downloadDriveKey)
            }
        }
    }

    /// The drive the Mac's disk goes to. nil: this device. The bookmark is the picked folder's; the disk
    /// inside it is a path relative to it.
    nonisolated static var installDrive: DriveRef? {
        get {
            guard let data = UserDefaults.standard.data(forKey: installDriveKey) else { return nil }
            return try? JSONDecoder().decode(DriveRef.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: installDriveKey)
            } else {
                UserDefaults.standard.removeObject(forKey: installDriveKey)
            }
        }
    }

    /// What a restore needs on this device when its disk is on a drive: its work directory, which is also
    /// idevicerestore's and usbmuxd's cache (host/install.c), a few GB, and the guest's memory file, up to
    /// the 4 GB install() gives the restore. 10 GB keeps both from fighting a full phone.
    static let restoreRoom: Int64 = 10 << 30

    /// Whether the one-time fill below has run: after it, the two rows are the only thing that moves a
    /// destination, so a later build that lets the download stay on this device is not undone at launch.
    private static let destinationsAdoptedKey = "henge.destinations.adopted"

    /// Builds up to v0.3.0-drive.2 kept only the download's drive, so after updating, a user who had chosen a
    /// drive found "Install on: this iPhone" again and the check asked for the Mac's whole disk. Builds up to
    /// v0.3.0-drive.3 could keep the drive for the disk and leave the download on the phone, which sent the next
    /// download there. Each destination is filled from the other once, at launch. Nothing downloaded is lost by
    /// it: downloadedImage() still finds a whole image on this device.
    nonisolated static func adoptSavedDrives() {
        guard !UserDefaults.standard.bool(forKey: destinationsAdoptedKey) else { return }
        if installDrive == nil, let download = downloadDrive {
            installDrive = DriveRef(bookmark: download.bookmark, name: download.name, path: download.path, file: nil)
        }
        if downloadDrive == nil, let disk = installDrive {
            downloadDrive = DriveRef(bookmark: disk.bookmark, name: disk.name, path: disk.path, file: "Restore images")
        }
        UserDefaults.standard.set(true, forKey: destinationsAdoptedKey)
    }

    /// Whether a path is where the file picker puts a copy of what it picked: an Inbox in the app's container.
    /// LiveContainer links its Inbox to the app's own, so a copied folder lands under Documents/Inbox too.
    nonisolated private static func isPickerCopy(_ path: String) -> Bool {
        path.contains("/Inbox/")
    }

    /// The cause and the fix when a pick came back as a copy inside Henge's own storage. Picking again only gives
    /// another copy until the cause is gone. The settings live in LiveContainer: its picker fix copies picked
    /// folders, and its bundle ID setting makes the signed app ID match the one the picker hands folders to.
    nonisolated private static var pickCopyAdvice: String {
        if Drive.isInLiveContainer {
            return "Henge is running inside LiveContainer, whose “(Legacy) Fix File Picker” setting copies picked folders. To use a drive, install Henge outside LiveContainer, signed with its own bundle ID. Or try LiveContainer's settings for Henge: turn off “(Legacy) Fix File Picker” and turn on “Use LiveContainer's Bundle ID”, then pick the drive again."
        }
        return "iOS does this when the file picker cannot open the folder in place, which happens when Henge is signed with another app's profile. Install Henge signed with its own bundle ID, then pick the folder on the drive again."
    }

    /// Said whenever a folder turns out to be inside Henge's own storage: the row would name a drive while
    /// everything kept there stayed on the phone, which is the one thing the drive is for. A copy the picker made
    /// (an Inbox path) gets the cause and the fix next to it; a folder picked inside Henge's own folder does not.
    nonisolated static func ownStorageText(_ name: String, at path: String) -> String {
        guard isPickerCopy(path) else {
            return "Henge got “\(name)” from inside its own storage on this \(Device.name) (\(path)), not from a drive, so anything kept there stays on this \(Device.name). Pick a folder on the drive itself; a folder under On My iPhone > Henge is on this \(Device.name)."
        }
        let head = "Henge got a copy of “\(name)”, not the folder on the drive: it is inside Henge's own storage on this \(Device.name) (\(path)), so anything kept there stays on this \(Device.name). "
        return head + pickCopyAdvice
    }

    /// Set when a saved destination turned out to be inside Henge's own storage and was dropped, so the Install
    /// screen says so: both rows going back to this iPhone is then explained, not a pick that did not stick.
    private static let forgottenDriveNoteKey = "henge.destinations.forgotten"

    nonisolated static var forgottenDriveNote: String? {
        get { UserDefaults.standard.string(forKey: forgottenDriveNoteKey) }
        set {
            if let newValue { UserDefaults.standard.set(newValue, forKey: forgottenDriveNoteKey) }
            else { UserDefaults.standard.removeObject(forKey: forgottenDriveNoteKey) }
        }
    }

    /// Where a saved destination lies inside Henge's own storage, or nil. The bookmark decides when it still
    /// resolves; the path it was picked at is the fallback, because iOS removes the copies it made in the Inbox
    /// and the bookmark then resolves to nothing at all — a saved "drive" that can never come back.
    nonisolated private static func ownStoragePath(_ ref: DriveRef) -> String? {
        if let url = Drive.resolve(ref) { return Drive.isOwnStorage(url) ? url.path : nil }
        return Drive.isOwnStorage(path: ref.path) ? ref.path : nil
    }

    /// Forgets a saved destination that is inside Henge's own storage. An earlier build could be handed one — a
    /// folder the document picker produced from iOS's own container — and keeping it would send the download and
    /// the disk onto the phone while the row still named a drive.
    nonisolated static func forgetOwnStorageDrives() {
        var dropped: [String] = []
        var droppedCopy = false
        if let ref = installDrive, let path = ownStoragePath(ref) {
            installDrive = nil
            dropped.append(ref.name)
            droppedCopy = droppedCopy || isPickerCopy(path)
            HengeLog.log("install", "Install on was \(ref.name) at \(path), inside this \(Device.name)'s own storage: forgotten")
        }
        if let ref = downloadDrive, let path = ownStoragePath(ref) {
            downloadDrive = nil
            dropped.append(ref.name)
            droppedCopy = droppedCopy || isPickerCopy(path)
            HengeLog.log("install", "Download to was \(ref.name) at \(path), inside this \(Device.name)'s own storage: forgotten")
        }
        guard !dropped.isEmpty else { return }
        let names = Set(dropped).sorted().map { "“\($0)”" }.joined(separator: " and ")
        forgottenDriveNote = "Henge dropped \(names) as a destination: "
            + (droppedCopy ? "it was a copy in Henge's own storage, not the drive." : "it is inside Henge's own storage, not on a drive.")
    }

    /// Checks a folder the user picked before anything relies on it: resolves it, opens its scope, makes the
    /// folders an install puts there and writes a small file. A drive Henge cannot write to then says so when it
    /// is picked, instead of the row going back to where it was as if nothing happened. nil when it is fine.
    nonisolated static func checkDrive(_ ref: DriveRef, folders: [String]) -> String? {
        guard let lease = DriveLease(ref: ref, mustExist: false) else {
            return "Henge cannot reach that folder. Keep the drive plugged in, and pick it again."
        }
        defer { lease.release() }
        let fm = FileManager.default
        guard fm.fileExists(atPath: lease.base.path) else {
            return "That drive is not connected. Plug it in, and pick it again."
        }
        // The URL iOS resolved and whether it gave Henge the folder's scope: a real drive pick and a copy iOS
        // made in the app's container differ in both, and this is the line that tells them apart. The drive's
        // format and file-size limit are here too: a report about a drive can be read against them.
        HengeLog.log("install", "checked “\(ref.name)” at \(lease.base.absoluteString); scope: \(lease.holdsScope ? "open" : "none"); \(driveFacts(lease.base))")
        if Drive.isOwnStorage(lease.base) {
            HengeLog.log("install", "picked “\(ref.name)” at \(lease.base.path): inside this \(Device.name)'s own storage, not a drive")
            return ownStorageText(ref.name, at: lease.base.path)
        }
        // FAT32 stops at 4 GB in one file: neither a restore image nor the Mac's disk fits on it, so the pick is
        // refused now, before a 4 GB download is wasted on a file that cannot grow past that.
        if let limit = Drive.maxFileSize(lease.base), limit < Self.smallestImage {
            HengeLog.log("install", "picked “\(ref.name)” at \(lease.base.path): a file there stops at \(ByteText.string(limit))")
            return smallFileText(ref.name, limit: limit, what: "the macOS download and the Mac's disk")
        }
        do {
            for folder in folders {
                try fm.createDirectory(at: lease.base.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            let probe = lease.base.appendingPathComponent(".henge-write-test")
            try Data([0]).write(to: probe)
            try fm.removeItem(at: probe)
        } catch {
            return "Henge cannot write to “\(ref.name)”: \(error.localizedDescription)"
        }
        return nil
    }

    /// The smallest file any install writes to a drive: the smallest restore image is ~12 GB, the Mac's disk
    /// 64 GB. A drive that cannot hold a file this big cannot hold anything Henge puts on it.
    nonisolated static let smallestImage: Int64 = MacOSRelease.all.map(\.bytes).min() ?? 12 << 30

    /// The drive's format, free space and file-size limit for the log. iOS mounts external drives through LIFS,
    /// so its own name for the format is the one that says what the drive is.
    nonisolated static func driveFacts(_ url: URL) -> String {
        let format = (try? url.resourceValues(forKeys: [.volumeLocalizedFormatDescriptionKey]))?.volumeLocalizedFormatDescription
            ?? Drive.fileSystemType(url) ?? "unknown format"
        let limit = Drive.maxFileSize(url).map { ", largest file \(ByteText.string($0))" } ?? ""
        return "\(format), \(ByteText.string(Drive.freeSpace(url))) free\(limit)"
    }

    /// Said when a drive cannot hold a file as big as what goes on it. FAT32 (MS-DOS (FAT) in Files) stops at
    /// 4 GiB - 1 byte: a download there dies at 4 GB and the 64 GB disk cannot be made. Erasing the drive as
    /// exFAT or APFS is the only cure, and erasing deletes what is on the drive, so the message says both.
    nonisolated static func smallFileText(_ name: String, limit: Int64, what: String) -> String {
        "“\(name)” cannot hold a file larger than \(ByteText.string(limit)) — FAT32 (MS-DOS (FAT) in Files) has this limit. That is too small for \(what). Save what is on the drive, then erase it in Files as APFS (or exFAT if you also use the drive on Windows): hold the drive under Locations, tap Erase, pick the format, and tap Erase again. Erasing deletes everything on the drive. Then pick the drive again."
    }

    /// Refuses a drive whose largest file is smaller than `bytes`, the file an install writes there. Logs the
    /// drive's facts either way.
    nonisolated static func smallFileRefusal(_ url: URL, bytes: Int64, what: String) -> String? {
        let name = Drive.volumeName(url) ?? url.lastPathComponent
        HengeLog.log("install", "drive “\(name)” at \(url.path): \(driveFacts(url))")
        guard let limit = Drive.maxFileSize(url), limit < bytes else { return nil }
        return smallFileText(name, limit: limit, what: what)
    }

    /// Where a run puts things, for the progress screen. A whole image downloaded before the drive was picked is
    /// used from where it lies, so the screen says that rather than promising a download that will not happen. The
    /// restore's working space is the one thing that always stays on this device, and saying so is what makes the
    /// space the phone needs make sense.
    static func placeText(disk: String?, download: String?, usesDownloadedCopy: Bool = false) -> String {
        let phone = "this \(Device.name)"
        let line: String
        if usesDownloadedCopy {
            line = (download.map { "The copy of macOS already on \(phone) moves to \($0)" }
                    ?? "The copy of macOS already on \(phone) is used")
                + (disk.map { "; the Mac's disk goes to \($0)" } ?? "; the Mac's disk stays on \(phone)") + "."
        } else if let disk, let download {
            line = disk == download ? "The download and the Mac's disk go to \(disk)."
                                    : "The download goes to \(download); the Mac's disk to \(disk)."
        } else if let disk {
            line = "The Mac's disk goes to \(disk); the download stays on \(phone)."
        } else if let download {
            line = "The download goes to \(download); the Mac's disk stays on \(phone)."
        } else {
            line = "The download and the Mac's disk stay on \(phone)."
        }
        guard disk != nil || download != nil else { return line }
        return line + " The restore's working space stays on \(phone)."
    }

    /// Bytes of the restore image the destination still has to receive: none once a whole one is there.
    static func remainingDownload(_ r: MacOSRelease) -> Int64 {
        if let image = downloadedImage(r) {
            // A whole image on this device still has to be written to the drive it was picked for.
            return imageIsOnPhone(r) ? image.bytes : 0
        }
        return max(r.bytes - (partSize(r) ?? 0), 0)
    }

    /// Free space the drive needs for the disk: ~26 GB on APFS, the whole 64 GB where holes are not kept.
    static func driveSpaceNeeded(_ r: MacOSRelease, sparse: Bool) -> Int64 { sparse ? r.macBytes : 64 << 30 }

    /// Where an install puts things and how much room each place needs. The note under the Install button
    /// and the check before it starts both read this, so they cannot disagree: a Mac whose disk is on a
    /// drive is never charged to the phone for that disk.
    struct SpacePlan: Equatable {
        struct Need: Equatable {
            /// The volume's name, for the note.
            var name: String
            var bytes: Int64
            /// "the Mac's disk", "the download", or "the Mac's disk and the download".
            var what: String
        }
        /// Free space this iPhone needs, and what it is for.
        var phone: Int64
        var phoneWhat: String
        /// What the drive holding the disk needs (0 when the disk is on the phone).
        var disk: Int64
        /// Whether the disk's drive keeps sparse files; if not, the disk takes its whole 64 GB.
        var diskSparse: Bool
        /// What a drive of its own needs for the download (0 when the download is with the disk or on the phone).
        var download: Int64
        /// The disk and the download share one drive: one budget for both.
        var bothOnOneDrive: Bool
        /// One line per place, in the order the destinations are shown.
        var needs: [Need]
    }

    /// - diskTo: the folder picked for the Mac's disk, nil for this device.
    /// - downloadTo: the folder picked for the restore image, nil for this device.
    static func plan(_ r: MacOSRelease, diskTo: URL?, downloadTo: URL?, downloadName: String? = nil) -> SpacePlan {
        let download = remainingDownload(r)
        var both = false
        if let diskTo, let downloadTo { both = Drive.sameDrive(diskTo, downloadTo) }
        var phone = diskTo == nil ? r.macBytes : restoreRoom
        var phoneWhat = diskTo == nil ? "the Mac's disk" : "the restore's working space"
        if downloadTo == nil && download > 0 {
            phone += download
            phoneWhat = diskTo == nil ? "the Mac's disk and the download" : "the restore's working space and the download"
        }
        var needs: [SpacePlan.Need] = []
        var disk: Int64 = 0
        var sparse = true
        if let diskTo {
            sparse = Drive.supportsSparseFiles(diskTo)
            disk = driveSpaceNeeded(r, sparse: sparse)
            var what = "the Mac's disk"
            if both && download > 0 {
                disk += download
                what = "the Mac's disk and the download"
            }
            needs.append(SpacePlan.Need(name: Drive.volumeName(diskTo) ?? diskTo.lastPathComponent, bytes: disk, what: what))
        }
        var elsewhere: Int64 = 0
        if let downloadTo, !both, download > 0 {
            elsewhere = download
            needs.append(SpacePlan.Need(name: downloadName ?? Drive.volumeName(downloadTo) ?? downloadTo.lastPathComponent,
                                        bytes: download, what: "the download"))
        }
        return SpacePlan(phone: phone, phoneWhat: phoneWhat, disk: disk, diskSparse: sparse,
                         download: elsewhere, bothOnOneDrive: both, needs: needs)
    }

    func reset() { if !busy { phase = .idle; place = ""; startedMac = false } }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    func start(_ release: MacOSRelease, name: String, ramMB: Int, cpus: Int, keepImage: Bool, diskDrive: DriveRef? = nil) {
        guard !busy else { return }
        phase = .checking
        startedMac = false
        machineName = name
        UIApplication.shared.isIdleTimerDisabled = true // the screen locking would suspend the download and the restore
        grace = UIApplication.shared.beginBackgroundTask(withName: "Henge install") {
            MainActor.assumeIsolated { Installer.shared.endGrace() }
        }
        Task {
            // A picked drive is a security-scoped folder: hold the disk's while the restore writes the disk
            // through it, and the download's while the IPSW is written there. Both go when this Task ends.
            let diskLease = diskDrive.flatMap { DriveLease(ref: $0) }
            let downloadLease = Self.downloadDrive.flatMap { DriveLease(ref: $0, mustExist: false) }
            defer {
                diskLease?.release()
                downloadLease?.release()
                UIApplication.shared.isIdleTimerDisabled = false
                endGrace()
            }
            var made: VirtualMac?
            do {
                if diskDrive != nil && diskLease == nil {
                    throw message("The drive the Mac's disk goes to is not connected. Plug it in, or set Install on to this \(Device.name).")
                }
                if Self.downloadDrive != nil && downloadLease == nil {
                    throw message("The drive the download goes to is not connected. Plug it in, or set Download to this \(Device.name).")
                }
                // The Restore images folder may not exist yet; the picked folder must.
                if let downloadLease, !FileManager.default.fileExists(atPath: downloadLease.base.path) {
                    throw message("The drive the download goes to is not connected. Plug it in, or set Download to this \(Device.name).")
                }
                // A folder inside Henge's own storage is not a drive, however it got saved: the download and the
                // disk would stay on this device while the row named a drive.
                if let diskLease, Drive.isOwnStorage(diskLease.base) {
                    throw message(Self.ownStorageText(diskDrive?.name ?? diskLease.base.lastPathComponent, at: diskLease.base.path))
                }
                if let downloadLease, Drive.isOwnStorage(downloadLease.base) {
                    throw message(Self.ownStorageText(Self.downloadDrive?.name ?? downloadLease.base.lastPathComponent, at: downloadLease.base.path))
                }
                HengeLog.log("install", "disk: \(diskLease?.base.path ?? "this \(Device.name)"); download: \(downloadLease?.base.path ?? "this \(Device.name)")")
                place = Self.placeText(disk: diskDrive?.name, download: Self.downloadDrive?.name,
                                       usesDownloadedCopy: Self.imageIsOnPhone(release))
                try checkSpace(release, diskTo: diskLease?.base, downloadTo: downloadLease?.base)
                let rom = try await BootROM.file() // before the long download, so a problem shows up at once
                HengeLog.log("install", "boot ROM ready")
                let ipsw = try await download(release)
                phase = .preparing
                var mac = try prepare(name: name, ramMB: ramMB, rom: rom, diskTo: diskLease?.base, on: diskDrive)
                mac.osName = release.name
                made = mac
                phase = .installing
                try await install(mac, ipsw: ipsw, cpus: cpus)
                if !keepImage { try? FileManager.default.removeItem(at: ipsw) }
                HengeLog.log("install", "\(name): installed \(release.name)")
                phase = .done("\(release.name) is installed on \(name). Quit Henge (swipe it away) and open it again, then tap Start.")
            } catch {
                HengeLog.log("install", "failed: \(error.localizedDescription)")
                // A half-installed Mac is no use, and its disk (on the drive too) can be many gigabytes.
                // The download stays.
                if let made, henge_vm_state() != 1 {
                    if let ref = made.diskDrive, let lease = DriveLease(ref: ref) {
                        try? FileManager.default.removeItem(at: lease.url)
                        lease.release()
                    }
                    try? FileManager.default.removeItem(at: made.directory)
                }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func checkSpace(_ r: MacOSRelease, diskTo: URL?, downloadTo: URL?) throws {
        let plan = Self.plan(r, diskTo: diskTo, downloadTo: downloadTo, downloadName: Self.downloadDrive?.name)
        let phoneFree = Drive.freeSpace(URL(fileURLWithPath: NSHomeDirectory()))
        // The figures the check enforces, in the log: a report about the wrong number can be read against them.
        let needs = plan.needs.map { "\(ByteText.string($0.bytes)) on \($0.name) (\($0.what))" }.joined(separator: ", ")
        HengeLog.log("install", "space: this \(Device.name) needs \(ByteText.string(plan.phone)) for \(plan.phoneWhat), has \(ByteText.string(phoneFree)) free"
                     + (needs.isEmpty ? "" : "; needs " + needs))
        if phoneFree > 0 && phoneFree < plan.phone {
            throw message("This install needs about \(ByteText.string(UInt64(plan.phone))) free on this \(Device.name) for \(plan.phoneWhat); it has \(ByteText.string(UInt64(phoneFree)))."
                          + (plan.disk > 0 ? " The Mac's disk itself goes on the drive." : ""))
        }
        if let diskTo, plan.disk > 0 {
            if let refusal = Self.smallFileRefusal(diskTo, bytes: 64 << 30, what: plan.bothOnOneDrive ? "the Mac's disk and the download" : "the Mac's disk") {
                throw message(refusal)
            }
            let free = Drive.freeSpace(diskTo)
            if free > 0 && free < plan.disk {
                throw message("The drive needs about \(ByteText.string(UInt64(plan.disk))) free for \(plan.bothOnOneDrive ? "the Mac's disk and the download" : "the Mac's disk")"
                              + (plan.diskSparse ? "" : " (it does not keep sparse files, so the disk takes its whole 64 GB)")
                              + "; it has \(ByteText.string(UInt64(free))).")
            }
        }
        if let downloadTo, plan.download > 0 {
            if let refusal = Self.smallFileRefusal(downloadTo, bytes: r.bytes, what: "the download") { throw message(refusal) }
            let free = Drive.freeSpace(downloadTo)
            if free > 0 && free < plan.download {
                throw message("The drive needs about \(ByteText.string(UInt64(plan.download))) free for the download; it has \(ByteText.string(UInt64(free))).")
            }
        }
    }

    // MARK: Download

    private func download(_ r: MacOSRelease) async throws -> URL {
        let dest = Self.imagePath(r)
        if let image = Self.downloadedImage(r) {
            // A whole image downloaded before the drive was picked belongs on the drive, not left on the phone for
            // the user to find again. A move that fails leaves it here and this uses it, rather than re-fetching.
            if Self.downloadDrive != nil, Self.imageIsOnPhone(r) {
                try Self.makeImageFolder()
                phase = .downloading
                received = 0
                expected = image.bytes
                if await moveImage(image.url, to: dest, bytes: image.bytes) {
                    HengeLog.log("install", "moved \(r.name) to \(dest.path)")
                    return dest
                }
            }
            HengeLog.log("install", "using the downloaded \(r.name) at \(image.url.path)")
            return image.url
        }
        Machines.excludeFromBackup(Machines.root)
        phase = .downloading
        // Into a .part file next to where it ends up: an interrupted download (no network, Henge closed or killed)
        // goes on from where it stopped next time, and Install's trash button deletes a partial one too (#58).
        let part = Self.partPath(r)
        HengeLog.log("install", "download folder: \(Self.imageDirectory.path)")
        received = RangedDownload.size(of: part)
        expected = r.bytes
        if received > 0 { HengeLog.log("install", "going on with \(r.name)'s download from \(ByteText.string(UInt64(received)))") }
        HengeLog.log("install", "downloading \(r.url.absoluteString)")
        var emptyAttempts = 0
        for attempt in 1...20 {
            // Every attempt: the folder is there and Henge can write to it. A folder that went away (iOS cleared
            // it, the drive was unplugged) says so now, not after a 20 GB download that lands nowhere.
            try Self.makeImageFolder()
            let d = RangedDownload(url: r.url, part: part) { have, total in
                Task { @MainActor in
                    Installer.shared.received = have
                    if total > 0 { Installer.shared.expected = total }
                }
            }
            do {
                try await d.run()
                // The file has to be there when the download is done: a file or folder removed under a long
                // download leaves the open handle writing to nothing, and the move would blame the folder. An
                // empty file is the other thing this sees — a connection that sent nothing — so they differ.
                guard FileManager.default.fileExists(atPath: part.path) else { throw Self.lostDownload() }
                guard RangedDownload.size(of: part) > 0 else { throw Self.emptyDownload() }
                try? FileManager.default.removeItem(at: dest)
                do {
                    try FileManager.default.moveItem(at: part, to: dest)
                } catch {
                    throw Self.lostDownload()
                }
                HengeLog.log("install", "downloaded \(r.name) to \(dest.path) (\(ByteText.string(Self.fileSize(dest) ?? 0)))")
                return dest
            } catch {
                let reason = Self.why(error)
                let failure = reason as NSError
                if Task.isCancelled || attempt == 20 { throw reason }
                // A folder or file that is not there does not come back by waiting: twenty attempts is twenty
                // more downloads, and the last failure is the one the user sees.
                if !Self.worthRetrying(reason) { throw reason }
                // An attempt that brings nothing back can take half an hour to fail; three of those is a network
                // or a server that will not work today, not a hiccup, and twenty is six hours of nothing.
                if failure.domain == "Henge", failure.code == 10 {
                    emptyAttempts += 1
                    if emptyAttempts >= 3 { throw reason }
                }
                HengeLog.log("install", "download interrupted (\(reason.localizedDescription)) at \(ByteText.string(UInt64(RangedDownload.size(of: part)))); going on")
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        throw message("The download kept failing.")
    }


    /// Where the download was going, said the way its failure needs it. Code 9: worthRetrying() stops on it, so
    /// a folder that went away does not cost twenty more downloads.
    private static func lostDownload() -> NSError {
        NSError(domain: "Henge", code: 9, userInfo: [NSLocalizedDescriptionKey:
            "Henge cannot write the download to \(downloadDrive?.name ?? "this \(Device.name)") any more: the folder it was going into is not there. Plug the drive in, and tap Install again."])
    }

    /// Nothing came back: the connection stalled, or the server sent no body. Another attempt is worth it — this
    /// is also the last thing on screen when three of them have failed, so it does not promise a retry.
    private static func emptyDownload() -> NSError {
        NSError(domain: "Henge", code: 10, userInfo: [NSLocalizedDescriptionKey:
            "The download came back with nothing in it. Check the connection, then tap Install again."])
    }

    /// Makes the download's folder and writes a byte there, before every attempt: a drive that was unplugged, or a
    /// folder iOS emptied, then stops the install at once instead of after a download that lands nowhere.
    private static func makeImageFolder() throws {
        do {
            try FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: true)
            let probe = imageDirectory.appendingPathComponent(".henge-write-test")
            try Data([0]).write(to: probe)
            try? FileManager.default.removeItem(at: probe)
        } catch {
            HengeLog.log("install", "the download folder \(imageDirectory.path) cannot be written: \(error.localizedDescription)")
            throw lostDownload()
        }
    }

    /// The reason to report for a failed attempt: RangedDownload's "couldn't create the download file" is the
    /// folder going away, and its own text does not say that. A write that fails on the drive (full, too large
    /// for its format, unplugged) arrives as a bare "The file couldn't be saved.": name the drive and what to
    /// check, and keep the system's own description beside it.
    private static func why(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == "Henge" && ns.code == 4 { return lostDownload() }
        guard ns.domain == NSCocoaErrorDomain || ns.domain == NSPOSIXErrorDomain else { return error }
        HengeLog.log("install", "writing the download failed: \(ns.domain) \(ns.code): \(String(describing: error))")
        if let drive = downloadDrive {
            return NSError(domain: "Henge", code: 11, userInfo: [NSLocalizedDescriptionKey:
                "Henge could not save the download on “\(drive.name)”: \(error.localizedDescription) Check that the drive is still plugged in, has enough free space, and is formatted as exFAT or APFS (FAT32 stops at 4 GB). What was downloaded so far is kept."])
        }
        return NSError(domain: "Henge", code: 11, userInfo: [NSLocalizedDescriptionKey:
            "Henge could not save the download on this \(Device.name): \(error.localizedDescription) Check that this \(Device.name) has free space. What was downloaded so far is kept."])
    }

    /// Whether another attempt can help: the network can, a folder or file that is not there cannot. Only the
    /// three codes RangedDownload uses for a broken transfer are retried (server answered, wrong range, ended
    /// early); everything else — a file that cannot be made, a folder that is gone — stops at once.
    private static func worthRetrying(_ error: Error) -> Bool {
        let ns = error as NSError
        switch ns.domain {
        case "Henge": return [3, 5, 7, 10].contains(ns.code)
        case NSCocoaErrorDomain, NSPOSIXErrorDomain: return false
        default: return true
        }
    }

    /// Copies a whole image downloaded before the drive was picked onto the drive. Beside its destination until it
    /// is whole, so a copy cut short is never mistaken for the image, and the phone's copy goes only after that: a
    /// copy that fails leaves it alone.
    private func moveImage(_ source: URL, to dest: URL, bytes: Int64) async -> Bool {
        let fm = FileManager.default
        let partial = dest.appendingPathExtension("moving")
        try? fm.removeItem(at: partial)
        do {
            try await Task.detached(priority: .utility) {
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                guard FileManager.default.createFile(atPath: partial.path, contents: nil),
                      let output = try? FileHandle(forWritingTo: partial) else { throw CocoaError(.fileWriteUnknown) }
                defer { try? output.close() }
                var done: Int64 = 0
                var reported: Int64 = 0
                while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty {
                    try output.write(contentsOf: chunk)
                    done += Int64(chunk.count)
                    if done - reported >= 64 << 20 {
                        reported = done
                        let progress = done
                        Task { @MainActor in Installer.shared.received = progress }
                    }
                }
                try output.synchronize()
            }.value
            let copied = ((try? fm.attributesOfItem(atPath: partial.path)[.size]) as? NSNumber)?.int64Value ?? -1
            guard copied == bytes else { throw CocoaError(.fileWriteUnknown) }
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: partial, to: dest)
            try? fm.removeItem(at: source)
            received = bytes
            return true
        } catch {
            try? fm.removeItem(at: partial)
            HengeLog.log("install", "moving \(source.lastPathComponent) to the drive failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: The new machine

    private func prepare(name: String, ramMB: Int, rom: URL, diskTo folder: URL?, on drive: DriveRef?) throws -> VirtualMac {
        // start() resolves the folder and its bookmark together.
        guard (folder == nil) == (drive == nil) else { throw message("The drive's folder is missing. Pick the drive again.") }
        // A new machine identity, as VZMacMachineIdentifier makes one: a random ECID.
        let ecid = UInt64.random(in: 1 << 40 ..< 1 << 62)
        var mac = VirtualMac(name: name, ecid: ecid, seed: 0, ramMB: ramMB, diskBytes: 64 << 30)
        (mac.screenWidth, mac.screenHeight) = Device.fittingScreen
        let fm = FileManager.default
        try fm.createDirectory(at: mac.directory, withIntermediateDirectories: true)
        Machines.excludeFromBackup(Machines.root)
        try? fm.removeItem(at: mac.rom)
        try fm.copyItem(at: rom, to: mac.rom)
        guard henge_make_aux(mac.aux.path) == 0 else { throw message("Cannot create the auxiliary storage.") }
        let info: [String: Any] = ["name": name, "ecid": ecid, "seed": 0, "ramMB": ramMB]
        try JSONSerialization.data(withJSONObject: info).write(to: mac.directory.appendingPathComponent("machine.json"))
        // The disk last, so nothing that can fail leaves a 64 GB sparse file on the user's drive. Only the disk
        // moves: the machine's folder, with its RAM file, the ROM and machine.json, stays where GuestMemory expects it.
        var disk = mac.disk
        if let folder {
            let dir = folder.appendingPathComponent("Henge", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let safe = name.replacingOccurrences(of: "/", with: "-")
            disk = dir.appendingPathComponent("\(safe) \(mac.id.uuidString.prefix(8)).img")
            try? fm.removeItem(at: disk)
        }
        guard fm.createFile(atPath: disk.path, contents: nil) else { throw message("Cannot create the disk.") }
        let h = try FileHandle(forWritingTo: disk)
        try h.truncate(atOffset: UInt64(64) << 30) // sparse: blocks are only used as macOS writes them
        try h.close()
        if let drive {
            // The folder's bookmark with the disk's path inside it: bookmarking the URL resolved from it
            // would be one more thing that can fail after the 64 GB file is already there.
            mac.diskDrive = DriveRef(bookmark: drive.bookmark, name: drive.name, path: drive.path,
                                     file: "Henge/\(disk.lastPathComponent)")
        }
        mac.diskBytes = 64 << 30
        HengeLog.log("install", "new machine \(name): ECID \(ecid), 64 GB disk")
        return mac
    }

    // MARK: The restore

    private func install(_ mac: VirtualMac, ipsw: URL, cpus: Int) async throws {
        guard JITBootstrap.ready else { throw message("Turn on JIT first: the installer runs the Mac's own restore system, which needs it.") }
        // The restore needs 2 GB, whatever the Mac is set to use afterwards, and gets at most 4 GB: the restore system
        // caches the ~15 GB it writes, so it fills all the memory it is given, and 10 GB of a 12 GB iPhone's RAM in use
        // (it is outside Henge's footprint, so iOS does not stop it) stalls the whole phone two thirds of the way through.
        var restoring = mac
        restoring.ramMB = min(max(mac.ramMB, 2048), 4096)
        let ram = GuestMemory.prepare(restoring)
        guard ram >= 2048 else { throw message("Installing needs a few more GB of free storage for the Mac's memory.") }
        setenv("HV_WRITE_CACHE", "0", 1) // the ~15 GB the restore writes goes straight to storage (host/disk.c); this process runs no other Mac
        let work = mac.directory.appendingPathComponent("restore", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var buffer = [CChar](repeating: 0, count: 256)
        startedMac = true
        let rc = henge_vm_install(mac.rom.path, mac.disk.path, mac.aux.path, mac.ecid, ipsw.path, work.path, ram, Int32(cpus),
                                  &buffer, buffer.count)
        if rc != 0 { throw message(String(cString: buffer)) }
        while true {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            step = Int(henge_install_step())
            stepProgress = henge_install_progress()
            if step == 100 { break }
            if step == 101 { throw message("The restore failed. The log (Settings, or Documents/henge.log) says why.") }
            if henge_vm_state() == 2 && step < 100 {
                // The restore ends with the machine restarting, and idevicerestore finishes a
                // little after; a stop with no result after that is a failure.
                for _ in 0..<90 where henge_install_step() < 100 { try await Task.sleep(nanoseconds: 1_000_000_000) }
                if henge_install_step() == 100 { break }
                throw message("The machine stopped during the restore (\(String(cString: henge_vm_exit_reason()))).")
            }
        }
        // In the list before anything else: stopping the restore system can take a while, and if Henge is
        // stopped meanwhile (the phone locked) a finished Mac must not be left on the disk unlisted.
        try? (mac.osName ?? "").write(to: mac.directory.appendingPathComponent(Machines.installedMarker), atomically: true, encoding: .utf8)
        Machines.shared.add(mac)
        HengeLog.log("install", "\(mac.name): restore finished, added to the Macs")
        if henge_vm_state() == 1 { henge_vm_stop() }
        try? FileManager.default.removeItem(at: work)
    }

    static func stepName(_ step: Int) -> String {
        switch step {
        case 0: return "Finding the Mac"
        case 1: return "Starting the installer"
        case 2: return "Writing macOS"
        case 3: return "Checking macOS"
        case 4: return "Installing firmware"
        case 6, 7: return "Installing system files"
        default: return "Installing"
        }
    }

    private func message(_ text: String) -> NSError {
        NSError(domain: "Henge", code: 2, userInfo: [NSLocalizedDescriptionKey: text])
    }
}

