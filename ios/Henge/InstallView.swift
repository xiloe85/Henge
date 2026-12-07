import SwiftUI
import UniformTypeIdentifiers

/// Download macOS (or use a copy already on this device) and install it on a new Mac.
struct InstallView: View {
    @ObservedObject private var installer = Installer.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @State private var jitReady = JITBootstrap.ready
    @StateObject private var display = DisplayRouter()
    @State private var release = MacOSRelease.all.first(where: Installer.haveImage) ?? MacOSRelease.recommended
    @State private var name = "Mac"
    @State private var ramGB = Device.suggestedRAMGB
    @State private var deleteAfter = false
    @State private var refresh = 0 // redraws the list when a download is deleted
    @State private var details = false
    @State private var stageStarted = Date()
    @State private var stageSeen = -1
    @State private var confirmDeleteDownload: MacOSRelease?
    @State private var pickingDisk = false
    @State private var pickingDownload = false
    @State private var pickingEverything = false
    /// Why a picked drive could not be kept, shown instead of leaving the row on this device as if nothing happened.
    @State private var driveError: String?
    /// The drive picked for this install's disk (nil: this device). It is kept in Installer, so quitting
    /// or reopening Henge cannot quietly put the Mac back on the phone.
    private var installDrive: DriveRef? { Installer.installDrive }
    @AppStorage("henge.cpus") private var cpus = 4

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    switch installer.phase {
                    case .idle: chooser
                    case .checking:
                        ProgressView("Preparing to install macOS…")
                            .padding(20)
                    case .downloading, .preparing, .installing: progress
                    case .done(let text): finished(text)
                    case .failed(let text): failed(text)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .deskColumn()
            }
            .background(Desk.page)
            .navigationTitle(installer.busy ? "Installing" : "Install macOS")
            .task {
                while !Task.isCancelled { // the region may be claimed after a hand-off to StikDebug
                    jitReady = JITBootstrap.ready
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            .fileImporter(isPresented: $pickingDisk, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): keepDisk(url)
                case .failure(let error): showImportFailure(error)
                }
            }
            .fileImporter(isPresented: $pickingDownload, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): keepDrive(url, everything: false)
                case .failure(let error): showImportFailure(error)
                }
            }
            .fileImporter(isPresented: $pickingEverything, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): keepDrive(url, everything: true)
                case .failure(let error): showImportFailure(error)
                }
            }
            .alert("That drive cannot be used", isPresented: Binding(get: { driveError != nil },
                                                                     set: { if !$0 { driveError = nil } })) {
                Button("OK", role: .cancel) { driveError = nil }
            } message: {
                Text(driveError ?? "")
            }
        }
    }

    // MARK: Choosing

    @ViewBuilder private var chooser: some View {
        DeskHeading("Version")
        VStack(spacing: 0) {
            ForEach(MacOSRelease.all) { r in
                HStack(spacing: 0) {
                    Button { release = r } label: { versionRow(r) }
                        .buttonStyle(.plain)
                    if (Installer.haveImage(r) || Installer.partSize(r) != nil) && !installer.busy { // restore images are 15-25 GB: deleting one should be easy to find
                        Button { confirmDeleteDownload = r } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Desk.dim)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete the \(r.name) download")
                        .padding(.trailing, 6)
                    }
                }
                    .contextMenu {
                        if Installer.haveImage(r) || Installer.partSize(r) != nil {
                            Button("Delete Download", role: .destructive) { confirmDeleteDownload = r }
                        }
                    }
                if r.id != MacOSRelease.all.last?.id { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
            }
        }
        .deskCard()
        .id(refresh)
        .confirmationDialog("Delete this download?", isPresented: Binding(get: { confirmDeleteDownload != nil }, set: { if !$0 { confirmDeleteDownload = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Download", role: .destructive) {
                if let r = confirmDeleteDownload { Installer.deleteImage(r) }
                refresh += 1
            }
        }

        DeskHeading("New Mac")
        VStack(spacing: 0) {
            TextField("Name", text: $name)
                .font(.system(size: 16))
                .padding(.horizontal, 17)
                .padding(.vertical, 14)
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            Stepper(value: $ramGB, in: Device.memoryChoices) {
                HStack {
                    Text("Memory").font(.system(size: 16))
                    Spacer()
                    Text("\(ramGB) GB").font(.system(size: 16, weight: .semibold))
                }
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 10)
            if let note = Device.memoryNote(ramGB) {
                Text(note)
                    .font(.system(size: 13))
                    .foregroundStyle(Desk.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 17)
                    .padding(.bottom, 10)
            }
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            Toggle("Delete the download after", isOn: $deleteAfter)
                .font(.system(size: 16))
                .padding(.horizontal, 17)
                .padding(.vertical, 10)
        }
        .deskCard()

        DeskHeading("Destination")
        VStack(spacing: 0) {
            Button { pickingDisk = true } label: {
                destinationRow("Install on", value: installDrive?.name ?? "This \(Device.name)")
            }
            .buttonStyle(.plain)
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            Button { pickingDownload = true } label: {
                destinationRow("Download to", value: Installer.downloadDrive?.name ?? "This \(Device.name)")
            }
            .buttonStyle(.plain)
            if !bothOnOneDrive {
                Rectangle().fill(Desk.hairline).frame(height: 0.5)
                Button { putEverythingOnOneDrive() } label: {
                    Text(chosenDriveName.map { "Put Everything on \($0)" } ?? "Put Everything on a Drive")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Desk.accentLight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 17)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if installDrive != nil || Installer.downloadDrive != nil {
                Rectangle().fill(Desk.hairline).frame(height: 0.5)
                Button {
                    Installer.installDrive = nil
                    Installer.downloadDrive = nil
                    refresh += 1
                } label: {
                    Text("Keep It All on this \(Device.name)")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Desk.accentLight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 17)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .deskCard()
        Text("The Mac's disk and the download can go on the drive. The Mac's machine folder, its memory and the restore's own working space stay on this \(Device.name).")
            .font(.system(size: 13))
            .foregroundStyle(Desk.dim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.top, 8)

        Button(Installer.haveImage(release) ? "Install" : "Download and Install") {
            installer.start(release, name: name.isEmpty ? "Mac" : name, ramMB: ramGB * 1024, cpus: cpus,
                            keepImage: !deleteAfter, diskDrive: installDrive)
        }
        .buttonStyle(DeskButtonStyle(enabled: jitReady && !Device.chipTooOld))
        .disabled(!jitReady || Device.chipTooOld)
        .padding(.top, 20)
        Text(Device.chipTooOld ? Device.chipTooOldText : jitReady ? needsText
                                : JITBootstrap.lastFailure ?? "Turn on JIT first. \(jit.automaticDescription)")
            .font(.system(size: 13))
            .foregroundStyle(Desk.dim)
            .multilineTextAlignment(.center)
            .padding(.top, 10)
        if !jitReady && !Device.chipTooOld {
            // Before any Mac exists, this is the only place to ask for JIT (#23).
            Button("Turn On JIT") { jit.enable() }
                .buttonStyle(DeskButtonStyle())
                .padding(.top, 12)
        }
    }

    /// The disk's drive. The first drive picked for either row takes the download too, so choosing a
    /// drive for the Mac means everything goes there, unless the download was given one before.
    private func keepDisk(_ url: URL) {
        let name = Drive.volumeName(url) ?? url.lastPathComponent
        guard let disk = Drive.ref(for: url, named: name) else {
            driveError = bookmarkFailure(name)
            return
        }
        // Only when nothing is downloaded yet: moving the download's folder would hide a whole image
        // already on the phone and download it again.
        let downloaded = MacOSRelease.all.contains { Installer.haveImage($0) || Installer.partSize($0) != nil }
        if Installer.downloadDrive == nil, !downloaded,
           let download = Drive.ref(for: url, file: "Restore images", named: name) {
            Installer.downloadDrive = download
        }
        Installer.installDrive = disk
        refresh += 1
    }

    /// Puts both destination rows on one drive: the disk straight there, the download in its Restore images folder.
    private func keepDrive(_ url: URL, everything: Bool) {
        let name = Drive.volumeName(url) ?? url.lastPathComponent
        guard let download = Drive.ref(for: url, file: "Restore images", named: name) else {
            driveError = bookmarkFailure(name)
            return
        }
        // A picked drive takes the disk too unless a working disk drive is already chosen, so a drive
        // chosen here cannot leave the Mac's disk (and its space) on the phone. A stale bookmark, though,
        // must not block the re-pick.
        let takesDisk = everything || !installDriveWorks
        let disk = takesDisk ? Drive.ref(for: url, named: name) : nil
        if takesDisk && disk == nil {
            driveError = bookmarkFailure(name)
            return
        }
        if let disk { Installer.installDrive = disk }
        Installer.downloadDrive = download
        refresh += 1
    }

    private func bookmarkFailure(_ name: String) -> String {
        "Henge could not keep a bookmark for “\(name)”. Keep the drive plugged in, pick it again, and make sure Henge can write to it."
    }

    /// Whether the disk's drive is reachable now: a stale bookmark should not block picking the drive again.
    private var installDriveWorks: Bool {
        guard let ref = Installer.installDrive, let lease = DriveLease(ref: ref) else { return false }
        lease.release()
        return true
    }

    /// One tap when a drive is already chosen for either row: the other row joins it without a second pick.
    private func putEverythingOnOneDrive() {
        let known = (installDrive ?? Installer.downloadDrive).flatMap { ref -> URL? in
            guard let lease = DriveLease(ref: ref, mustExist: false) else { return nil }
            defer { lease.release() }
            return FileManager.default.fileExists(atPath: lease.base.path) ? lease.base : nil
        }
        if let known {
            keepDrive(known, everything: true)
        } else {
            pickingEverything = true
        }
    }

    private func showImportFailure(_ error: Error) {
        let ns = error as NSError
        guard !(ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError) else { return }
        driveError = ns.localizedDescription
    }

    private var chosenDriveName: String? {
        installDrive?.name ?? Installer.downloadDrive?.name
    }

    private var bothOnOneDrive: Bool {
        guard let install = installDrive.flatMap(Drive.resolve),
              let download = Installer.downloadDrive.flatMap(Drive.resolve) else { return false }
        return Drive.sameDrive(install, download)
    }

    /// What the install needs where, from the same plan checkSpace enforces. The phone's figure comes
    /// first and is named, so a drive's disk can never be read as phone storage.
    private var needsText: String {
        let download = Installer.downloadDrive
        let diskLease = installDrive.flatMap { DriveLease(ref: $0) }
        let downloadLease = download.flatMap { DriveLease(ref: $0, mustExist: false) }
        defer {
            diskLease?.release()
            downloadLease?.release()
        }
        let downloadReady = download == nil
            || (downloadLease.map { FileManager.default.fileExists(atPath: $0.base.path) } ?? false)
        let diskMissing = installDrive != nil && diskLease == nil
        if diskMissing || !downloadReady {
            let name = diskMissing ? (installDrive?.name ?? "The drive") : (download?.name ?? "The drive")
            return "\(name) is not connected. Plug it in, or tap Keep It All on this \(Device.name) to install from the phone."
        }
        let plan = Installer.plan(release, diskTo: diskLease?.base, downloadTo: downloadLease?.base,
                                  downloadName: download?.name)
        var clauses = ["\(size(plan.phone)) free on this \(Device.name) (\(plan.phoneWhat))"]
        for need in plan.needs { clauses.append("\(size(need.bytes)) on \(need.name) (\(need.what))") }
        let list = clauses.count == 1 ? clauses[0]
            : clauses.dropLast().joined(separator: ", ") + " and " + clauses[clauses.count - 1]
        return "Needs " + list + ". "
            + (plan.needs.isEmpty ? "Keep Henge open." : "Keep Henge open and the drive plugged in.")
    }

    private func size(_ bytes: Int64) -> String { ByteText.string(UInt64(bytes)) }

    private func destinationRow(_ title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 16)).foregroundStyle(Desk.text)
            Spacer(minLength: 4)
            Text(value).font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.dim).lineLimit(1)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.faint)
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    private func versionRow(_ r: MacOSRelease) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(r.name).font(.system(size: 16, weight: .medium)).foregroundStyle(Desk.text)
                if let size = Installer.imageSize(r) {
                    Text("Downloaded, \(ByteText.string(UInt64(size)))").font(.system(size: 13)).foregroundStyle(Desk.good)
                } else if let part = Installer.partSize(r) {
                    Text("\(ByteText.string(UInt64(part))) of \(ByteText.string(UInt64(r.bytes))) downloaded: goes on from there")
                        .font(.system(size: 13)).foregroundStyle(Desk.dim)
                } else {
                    Text("\(ByteText.string(UInt64(r.bytes))) download").font(.system(size: 13)).foregroundStyle(Desk.dim)
                }
                Text(r.note).font(.system(size: 13)).foregroundStyle(Desk.dim)
            }
            Spacer()
            if release == r { Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(Desk.accentLight) }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    // MARK: Going

    private static let stages = ["Download", "Start installer", "Write macOS", "Check macOS", "Finish"]

    private var stage: Int {
        switch installer.phase {
        case .downloading: return 0
        case .preparing: return 1
        default:
            switch installer.step {
            case 0, 1: return 1
            case 2: return 2
            case 3: return 3
            default: return 4
            }
        }
    }

    private var fraction: Double {
        if case .downloading = installer.phase {
            return installer.expected > 0 ? Double(installer.received) / Double(installer.expected) : 0
        }
        return installer.stepProgress
    }

    /// From how this step has gone so far; nothing until there is enough to go on.
    private var timeLeft: String? {
        let elapsed = Date().timeIntervalSince(stageStarted)
        guard stageSeen == stage, fraction > 0.03, fraction < 1, elapsed > 10 else { return nil }
        let minutes = Int((elapsed / fraction * (1 - fraction) / 60).rounded(.up))
        return minutes <= 1 ? "About a minute left in this step" : "About \(minutes) minutes left in this step"
    }

    @ViewBuilder private var progress: some View {
        Text("\(release.name) on this \(Device.name). Keep Henge open.")
            .font(.system(size: 16))
            .foregroundStyle(Desk.dim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.bottom, 16)

        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 0) {
                Text("\(Int(fraction * 100))%")
                    .font(.system(size: 66, weight: .bold))
                    .monospacedDigit()
                Text(timeLeft ?? "Step \(stage + 1) of \(Self.stages.count)")
                    .font(.system(size: 15))
                    .foregroundStyle(Desk.dim)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                DeskBar(fraction: fraction, height: 11)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .deskCard(radius: 30)
        }
        .onChange(of: stage) { value in
            stageSeen = value
            stageStarted = Date()
        }
        .onAppear {
            stageSeen = stage
            stageStarted = Date()
        }

        DeskHeading("Steps")
        VStack(spacing: 0) {
            ForEach(Array(Self.stages.enumerated()), id: \.offset) { i, title in
                HStack {
                    Text(title)
                        .font(.system(size: 16, weight: i == stage ? .semibold : .regular))
                        .foregroundStyle(i > stage ? Desk.faint : Desk.text)
                    Spacer()
                    if i < stage {
                        Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(Desk.good)
                    } else if i == stage {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.horizontal, 17)
                .padding(.vertical, 13)
                if i < Self.stages.count - 1 { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
            }
        }
        .deskCard()

        Button(details ? "Hide details" : "Show details") { withAnimation { details.toggle() } }
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Desk.accentLight)
            .padding(.top, 14)
        if details {
            VStack(spacing: 12) {
                if case .installing = installer.phase {
                    BootDisplay(display: display, role: .device)
                        .aspectRatio(16.0 / 10.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                }
                LogTail()
            }
            .padding(14)
            .deskCard()
            .padding(.top, 10)
        }
    }

    private func finished(_ text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(Desk.good).padding(.top, 8)
            Text("Installed").font(.system(size: 24, weight: .bold))
            Text(text).font(.system(size: 15)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .deskCard(radius: 30)
        .padding(.top, 8)
    }

    @ViewBuilder private func failed(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("It did not work").font(.system(size: 22, weight: .bold))
            Text(text).font(.system(size: 15))
            Text("Quit Henge (swipe it away) and open it again before trying again: only one Mac can start per launch.")
                .font(.system(size: 13)).foregroundStyle(Desk.dim)
            Button("Back") { installer.reset() }.buttonStyle(DeskButtonStyle()).padding(.top, 6)
        }
        .padding(18)
        .deskCard(radius: 30)
        .padding(.top, 8)
        DeskHeading("Log")
        LogTail().padding(14).frame(maxWidth: .infinity, alignment: .leading).deskCard()
    }
}

/// The last lines of Henge's log.
private struct LogTail: View {
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                lines = Array(HengeLog.recentLines(14))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}
