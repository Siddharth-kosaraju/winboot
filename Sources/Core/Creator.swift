import CryptoKit
import Foundation

struct CreationProgress {
    enum Stage: Int, CaseIterable {
        case preparing, building, writing, erasing, copying, splitting, verifying, finishing
        /// One continuous write, or file by file when the Mac is short of space.
        static let imagePlan: [Stage] = [.preparing, .building, .writing, .verifying, .finishing]
        static let directPlan: [Stage] = [.preparing, .erasing, .copying, .splitting, .verifying, .finishing]
        var title: String {
            switch self {
            case .preparing: return "Checking the ISO and drive"
            case .building: return "Preparing the Windows files on this Mac"
            case .writing: return "Writing to the USB drive"
            case .erasing: return "Formatting the USB drive"
            case .copying: return "Copying Windows files"
            case .splitting: return "Copying the Windows image"
            case .verifying: return "Verifying the USB drive"
            case .finishing: return "Finishing and ejecting"
            }
        }
    }
    var stage: Stage
    /// 0...1 within the stage; nil when unknown.
    var fraction: Double?
    var detail: String
    var plan = Stage.imagePlan
}

/// Turns a USB drive into a Windows installer. Blocking; call off the main thread.
/// Used by one background queue only, hence safe to hand over.
final class UsbCreator: @unchecked Sendable {
    static let volumeName = "WINSETUP"
    /// Part size for the split image, in MiB. Microsoft's documentation uses 3800.
    static let partSizeMiB = 3800
    /// MBR partition tables cannot address more than 2 TiB.
    static let maxDriveSize: UInt64 = 2_199_023_255_552

    struct Options {
        var verify = true
        var eject = true
        var allowDiskImages = false // tests only
        var forceDirect = false // tests only
    }

    private let isoPath: String
    private let drive: Drive
    private let options: Options
    private let cancel: CancelToken
    private let report: (CreationProgress) -> Void
    private let log: (String) -> Void
    private var plan = CreationProgress.Stage.imagePlan
    /// Where files are copied to; the copying stages report under this name.
    private var buildingImage = false

    init(isoPath: String, drive: Drive, options: Options = Options(), cancel: CancelToken,
         progress: @escaping (CreationProgress) -> Void, log: @escaping (String) -> Void) {
        self.isoPath = isoPath
        self.drive = drive
        self.options = options
        self.cancel = cancel
        self.report = progress
        self.log = log
    }

    static func sizeProblem(drive: Drive, requiredSize: UInt64) -> String? {
        if drive.size < requiredSize {
            return "This USB drive is too small: it holds \(formatBytes(drive.size)) and this ISO needs \(formatBytes(requiredSize)). Use a \(recommendedSize(for: requiredSize)) GB or larger drive."
        }
        if drive.size > maxDriveSize { return "This drive is larger than 2 TB, which is not supported. Use a smaller USB drive." }
        return nil
    }

    static func recommendedSize(for bytes: UInt64) -> Int {
        // Drives hold a little less than their label says.
        [8, 16, 32, 64, 128].first { Double($0) * 0.93e9 >= Double(bytes) } ?? 256
    }

    /// Returns whether the finished drive was also ejected.
    func run() throws -> Bool {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Creating Windows USB drive")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        // Everything that can fail without touching the drive comes first.
        step(.preparing, nil, "Opening the ISO…")
        let wimlib = try Wimlib.path()
        let image = try WindowsImage.open(isoPath, cancel: cancel)
        defer { image.close() }
        log("ISO: \(image.description), \(formatBytes(image.totalBytes)), \(image.files.count) files")
        if let problem = Self.sizeProblem(drive: drive, requiredSize: image.requiredDriveSize) { throw WinbootError(problem) }
        var work: String?
        defer { if let work { try? FileManager.default.removeItem(atPath: work) } }
        var bigImage = image.splitImage.map { (path: image.mountPoint + "/" + $0.relativePath, size: $0.size) }
        if image.isSolid, let big = bigImage {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Winboot-work-\(UUID().uuidString)").path
            work = folder
            bigImage = try convert(big, in: folder, image: image)
        }
        try cancel.check()

        if options.forceDirect || !Self.hasRoom(for: image) {
            plan = CreationProgress.Stage.directPlan
            log("Copying file by file")
            try copyDirectly(image, bigImage, wimlib: wimlib)
        } else {
            try writeAsImage(image, bigImage, wimlib: wimlib)
        }

        step(.finishing, nil, "Writing the last data. Do not unplug the drive yet…")
        sync()
        var ejected = false
        if options.eject {
            let result = try? runCommand("/usr/sbin/diskutil", ["eject", drive.bsdName], timeout: 300)
            ejected = result?.status == 0
            if !ejected { log("Could not eject the drive: \(result?.complaint ?? "no response")") }
        }
        log("Done")
        return ejected
    }

    // MARK: - The two ways to fill the drive

    /// Whether the Mac has space for a temporary copy of the drive's contents.
    private static func hasRoom(for image: WindowsImage) -> Bool {
        let free = (try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0
        return free > Int64(clamping: image.requiredDriveSize + 5_000_000_000)
    }

    /// Builds the whole drive on the Mac, then writes it in one pass.
    private func writeAsImage(_ image: WindowsImage, _ bigImage: (path: String, size: UInt64)?, wimlib: String) throws {
        // Open the drive first: the password prompt comes while the person is
        // still there, and from then on it cannot be confused with another.
        step(.preparing, nil, "Waiting for your permission to write to the drive. Enter your Mac password if asked…")
        try checkDrive()
        try unmountDrive()
        let raw = try RawDrive(bsdName: drive.bsdName, expectedSize: drive.size, cancel: cancel)
        try checkDrive()

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Winboot-work-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        step(.building, 0, "Starting…")
        let target = try DriveImage(folder: folder, size: drive.size, volumeName: Self.volumeName)
        defer { try? target.detach() }
        buildingImage = true
        try prepareVolume(target.mountPoint)
        _ = try copyFiles(from: image, to: target.mountPoint)
        if let big = bigImage, let item = image.splitImage {
            let first = try split(big, as: item.relativePath, to: target.mountPoint, wimlib: wimlib)
            // Catches a damaged ISO while the drive is still untouched.
            if options.verify { try checkSplitImage(target.mountPoint + "/" + first, wimlib: wimlib, from: 0.6, share: 0.4) }
        }
        removeCompanionFiles(target.mountPoint, keeping: image)
        buildingImage = false
        try target.detach()
        let extents = try target.usedExtents(alignedTo: RawDrive.alignment)
        let total = extents.reduce(UInt64(0)) { $0 + $1.length }
        log("Built drive image: \(formatBytes(total)) in \(extents.count) piece(s)")
        try cancel.check()

        var rate = RateMeter(total: total)
        step(.writing, 0, "Starting…")
        let skipped = try raw.write(target, extents: extents, cancel: cancel) { count in
            rate.add(count)
            self.step(.writing, rate.fraction, rate.text)
        }
        log("Wrote \(formatBytes(total - skipped)), kept \(formatBytes(skipped)) already on the drive, at \(rate.speed)")
        if options.verify {
            rate = RateMeter(total: total)
            step(.verifying, 0, "Starting…")
            try raw.verify(target, extents: extents, cancel: cancel) { count in
                rate.add(count)
                self.step(.verifying, rate.fraction, rate.text)
            }
            log("Verified at \(rate.speed)")
        }
    }

    /// Slower, but needs no space on the Mac.
    private func copyDirectly(_ image: WindowsImage, _ bigImage: (path: String, size: UInt64)?, wimlib: String) throws {
        let partition = try erase()
        var volume = try waitForMount(partition)
        log("Formatted \(drive.bsdName); mounted at \(volume)")
        try prepareVolume(volume)
        let hashes = try copyFiles(from: image, to: volume)
        var firstPart: String?
        if let big = bigImage, let item = image.splitImage {
            firstPart = try split(big, as: item.relativePath, to: volume, wimlib: wimlib)
        }
        removeCompanionFiles(volume, keeping: image)
        if options.verify {
            step(.verifying, 0, "Flushing data to the drive…")
            // Remounting drops cached data, so verification reads the drive itself.
            try remount(partition, at: &volume)
            try verify(image: image, hashes: hashes, firstPart: firstPart, volume: volume, wimlib: wimlib)
        }
    }

    /// Converts a solid image on the Mac's disk, before the drive is erased.
    private func convert(_ big: (path: String, size: UInt64), in folder: String, image: WindowsImage) throws -> (path: String, size: UInt64) {
        step(.preparing, 0, "Converting the Windows image…")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let free = try URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
        guard free > Int64(clamping: big.size * 2) else {
            throw WinbootError("This ISO has to be converted first, which needs \(formatBytes(big.size * 2)) of free space on this Mac. Free up space and try again. Nothing was erased.")
        }
        let output = folder + "/install.wim"
        try Wimlib.convert(big.path, to: output, cancel: cancel) { [self] percent in
            step(.preparing, Double(percent) / 100, "Converting the Windows image: \(percent)%. The drive is not touched yet.")
        }
        var info = stat()
        guard stat(output, &info) == 0 else { throw readError(errno, path: output) }
        let size = UInt64(info.st_size)
        if let problem = Self.sizeProblem(drive: drive, requiredSize: image.requiredDriveSize(withImageSize: size)) { throw WinbootError(problem) }
        log("Converted solid image: \(formatBytes(big.size)) to \(formatBytes(size))")
        return (output, size)
    }

    // MARK: - Formatting

    /// The drive may have been swapped since it was picked. Look again, and go
    /// on only if the very same device is still there and still eligible.
    private func checkDrive() throws {
        let current = DriveScanner.scan(includeDiskImages: options.allowDiskImages, excludingPath: isoPath)
        guard current.contains(where: { $0.id == drive.id && $0.bsdName == drive.bsdName && $0.size == drive.size }) else {
            throw WinbootError("The USB drive is no longer connected, or changed since you chose it. Nothing was erased. Choose the drive again.")
        }
    }

    private func unmountDrive() throws {
        let unmount = try runCommand("/usr/sbin/diskutil", ["unmountDisk", drive.bsdName], timeout: 120)
        guard unmount.status == 0 else {
            throw WinbootError("The USB drive is in use. Close any files, apps or Terminal windows using it and try again. Nothing was erased. (\(unmount.complaint))")
        }
    }

    private func erase() throws -> String {
        step(.erasing, nil, "Erasing \(drive.model)…")
        try checkDrive()
        try unmountDrive()
        try cancel.check()
        // MBR + FAT32 is the layout every UEFI firmware can start from.
        // Not cancellable: stopping here would leave a half-written table.
        let result = try runCommand("/usr/sbin/diskutil",
            ["eraseDisk", "MS-DOS FAT32", Self.volumeName, "MBRFormat", drive.bsdName], timeout: 300)
        guard result.status == 0 else {
            throw WinbootError("macOS could not format the USB drive. It may be write-protected or faulty. (\(result.complaint))")
        }
        try cancel.check()
        return drive.bsdName + "s1"
    }

    private func waitForMount(_ partition: String) throws -> String {
        for attempt in 0..<60 {
            if let path = DriveScanner.mountPoint(ofBSDName: partition) { return path }
            if attempt == 10 { _ = try? runCommand("/usr/sbin/diskutil", ["mount", partition], timeout: 30) }
            try cancel.check()
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw WinbootError("The formatted USB drive did not appear. Unplug it, plug it back in, and try again.")
    }

    private func remount(_ partition: String, at volume: inout String) throws {
        sync()
        let result = try runCommand("/usr/sbin/diskutil", ["unmount", partition], timeout: 600)
        guard result.status == 0 else {
            throw WinbootError("The USB drive could not be reopened for verification because another app is using it. Try again. (\(result.complaint))")
        }
        _ = try runCommand("/usr/sbin/diskutil", ["mount", partition], timeout: 120)
        volume = try waitForMount(partition)
    }

    /// Stops Spotlight and the file-event recorder from storing an index and
    /// an activity log on the drive. Both markers are empty files.
    private func prepareVolume(_ volume: String) throws {
        let marker = volume + "/.metadata_never_index"
        guard FileManager.default.createFile(atPath: marker, contents: nil) else {
            throw writeError(errno == 0 ? EACCES : errno, path: marker)
        }
        mkdir(volume + "/.fseventsd", 0o755)
        FileManager.default.createFile(atPath: volume + "/.fseventsd/no_log", contents: nil)
    }

    /// On FAT32, macOS stores its own attributes for every file it creates in a
    /// hidden "._name" file beside it. Windows has no use for them.
    private func removeCompanionFiles(_ volume: String, keeping image: WindowsImage) {
        let originals = Set(image.files.map(\.relativePath))
        var companions: [String] = []
        // readdir, because FileManager leaves these files out of its listings.
        for directory in [""] + image.directories.map({ $0 + "/" }) + [".fseventsd/"] {
            guard let stream = opendir(volume + "/" + directory) else { continue }
            defer { closedir(stream) }
            while let entry = readdir(stream) {
                let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                if name.hasPrefix("._"), !originals.contains(directory + name) { companions.append(directory + name) }
            }
        }
        for path in companions { unlink(volume + "/" + path) }
        log("Removed \(companions.count) hidden macOS files")
    }

    // MARK: - Copying

    private func copyFiles(from image: WindowsImage, to volume: String) throws -> [String: SHA256.Digest] {
        let total = image.files.reduce(UInt64(0)) { $0 + $1.size }
        step(.copying, 0, "Starting…")
        for directory in image.directories {
            let path = volume + "/" + directory
            if mkdir(path, 0o755) != 0, errno != EEXIST { throw writeError(errno, path: path) }
        }
        var done: UInt64 = 0
        var hashes: [String: SHA256.Digest] = [:]
        for file in image.files {
            hashes[file.relativePath] = try stream(image.mountPoint + "/" + file.relativePath,
                                                   to: volume + "/" + file.relativePath, expected: file.size) { count in
                done += count
                self.step(.copying, total == 0 ? 1 : Double(done) / Double(total),
                          "\(formatBytes(done)) of \(formatBytes(total)) — \(file.relativePath)")
            }
        }
        log("Copied \(image.files.count) files, \(formatBytes(total))")
        return hashes
    }

    /// Reads a file, optionally writing it to `destination`, and returns its hash.
    private func stream(_ source: String, to destination: String?, expected: UInt64,
                        advance: (UInt64) -> Void) throws -> SHA256.Digest {
        let input = open(source, O_RDONLY)
        guard input >= 0 else { throw readError(errno, path: source) }
        defer { Darwin.close(input) }
        var output: Int32 = -1
        if let destination {
            output = open(destination, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard output >= 0 else { throw writeError(errno, path: destination) }
            // Skip the cache so progress reflects the drive's real speed.
            _ = fcntl(output, F_NOCACHE, 1)
        }
        defer { if output >= 0 { Darwin.close(output) } }

        let capacity = 4 * 1_048_576
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16_384)
        defer { buffer.deallocate() }
        var hasher = SHA256()
        var total: UInt64 = 0
        while true {
            try cancel.check()
            let count = read(input, buffer, capacity)
            if count < 0 { if errno == EINTR { continue }; throw readError(errno, path: source) }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            var offset = 0
            while output >= 0, offset < count {
                let written = write(output, buffer + offset, count - offset)
                if written < 0 { if errno == EINTR { continue }; throw writeError(errno, path: destination!) }
                offset += written
            }
            total += UInt64(count)
            advance(UInt64(count))
        }
        guard total == expected else { throw WinbootError("“\((source as NSString).lastPathComponent)” is incomplete.") }
        return hasher.finalize()
    }

    private func split(_ item: (path: String, size: UInt64), as relativePath: String, to volume: String, wimlib: String) throws -> String {
        let name = (relativePath as NSString).deletingPathExtension + ".swm"
        let first = volume + "/" + name
        let folder = (first as NSString).deletingLastPathComponent
        step(.splitting, 0, "Starting…")
        let result = try runCommand(wimlib,
            ["split", item.path, first, String(Self.partSizeMiB)],
            cancel: cancel, onTick: { [self] in
                let written = min(Self.parts(in: folder).reduce(0) { $0 + $1.size }, item.size)
                step(.splitting, Double(written) / Double(item.size), "\(formatBytes(written)) of \(formatBytes(item.size))")
            })
        guard result.status == 0 else {
            throw WinbootError(buildingImage
                ? "The Windows image could not be prepared. The ISO may be damaged, or this Mac is out of space. Nothing was erased. (\(result.complaint))"
                : "Copying the Windows image failed. The USB drive may be faulty or was unplugged, or the ISO is damaged. (\(result.complaint))")
        }
        let parts = Self.parts(in: folder)
        // A single resource bigger than the part size could push a part over
        // the limit; the write would then have failed, but make sure.
        guard !parts.isEmpty, parts.allSatisfy({ $0.size < WindowsImage.fat32Limit }) else {
            throw WinbootError("The Windows image in this ISO could not be split correctly.")
        }
        log("Split \(relativePath) into " + parts.map { "\($0.name) (\(formatBytes($0.size)))" }.joined(separator: ", "))
        return name
    }

    private static func parts(in folder: String) -> [(name: String, size: UInt64)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { $0.lowercased().hasSuffix(".swm") && !$0.hasPrefix("._") }.sorted().compactMap { name in
            var info = stat()
            return stat(folder + "/" + name, &info) == 0 ? (name, UInt64(info.st_size)) : nil
        }
    }

    // MARK: - Verifying

    private func verify(image: WindowsImage, hashes: [String: SHA256.Digest], firstPart: String?,
                        volume: String, wimlib: String) throws {
        let plain = image.files.reduce(UInt64(0)) { $0 + $1.size }
        let share = Double(plain) / Double(max(image.totalBytes, 1))
        var done: UInt64 = 0
        for file in image.files {
            let digest: SHA256.Digest
            do {
                digest = try stream(volume + "/" + file.relativePath, to: nil, expected: file.size) { count in
                    done += count
                    self.step(.verifying, share * Double(done) / Double(max(plain, 1)),
                              "\(formatBytes(done)) of \(formatBytes(plain)) — \(file.relativePath)")
                }
            } catch let error as CancelledError { throw error } catch {
                throw WinbootError("“\(file.relativePath)” cannot be read back from the USB drive. The drive is probably faulty; use another one.")
            }
            guard digest == hashes[file.relativePath] else {
                throw WinbootError("“\(file.relativePath)” was not written correctly. The USB drive is probably faulty; use another one.")
            }
        }
        if let firstPart {
            try checkSplitImage(volume + "/" + firstPart, wimlib: wimlib, from: share, share: 1 - share)
        }
        log("Verified all files")
    }

    private func checkSplitImage(_ first: String, wimlib: String, from start: Double, share: Double) throws {
        let glob = (first as NSString).deletingPathExtension + "*.swm"
        let stage: CreationProgress.Stage = buildingImage ? .building : .verifying
        let result = try runCommand(wimlib, ["verify", first, "--ref=" + glob], cancel: cancel, onOutput: { [self] text in
            // e.g. "Verifying file data: 2048 MiB of 25 GiB (8%) done"
            guard let percent = Wimlib.percentage(in: text) else { return }
            step(stage, start + share * Double(percent) / 100, "Checking the Windows image: \(percent)%")
        })
        guard result.status == 0 else {
            throw WinbootError(buildingImage
                ? "The ISO is damaged. Download it again. Nothing was erased. (\(result.complaint))"
                : "The Windows image on the USB drive is damaged. Either the ISO download is damaged or the drive is faulty. Download the ISO again, or use another drive. (\(result.complaint))")
        }
    }

    // MARK: - Helpers

    private func step(_ stage: CreationProgress.Stage, _ fraction: Double?, _ detail: String) {
        var stage = stage, fraction = fraction
        if buildingImage, stage == .copying || stage == .splitting {
            // Both belong to the building stage, with fixed shares of its bar.
            fraction = fraction.map { stage == .copying ? $0 * 0.1 : 0.1 + $0 * (options.verify ? 0.5 : 0.9) }
            stage = .building
        }
        report(CreationProgress(stage: stage, fraction: fraction.map { min(max($0, 0), 1) }, detail: detail, plan: plan))
    }

    private func readError(_ code: Int32, path: String) -> WinbootError {
        WinbootError("“\((path as NSString).lastPathComponent)” could not be read (\(String(cString: strerror(code)))).")
    }

    private func writeError(_ code: Int32, path: String) -> WinbootError {
        if buildingImage {
            return WinbootError("Preparing “\((path as NSString).lastPathComponent)” on this Mac failed (\(String(cString: strerror(code)))). Nothing was erased.")
        }
        switch code {
        case EPERM, EACCES:
            return WinbootError("macOS did not allow Winboot to write to the USB drive. In System Settings › Privacy & Security › Files and Folders, turn on Removable Volumes for Winboot, then try again.")
        case ENOSPC:
            return WinbootError("The USB drive is full. Use a larger one.")
        case ENXIO, ENOENT, EIO, ENODEV:
            return WinbootError("Writing to the USB drive failed. It was unplugged or is faulty. Try another port or drive.")
        default:
            return WinbootError("Writing “\((path as NSString).lastPathComponent)” failed (\(String(cString: strerror(code)))).")
        }
    }
}

/// Speed and time left, e.g. "3.2 GB of 9.1 GB at 8.4 MB/s, about 12 min left".
struct RateMeter {
    let total: UInt64
    private let start = Date()
    private var done: UInt64 = 0
    init(total: UInt64) { self.total = total }
    /// Progress over the last 20 seconds, so the estimate follows the drive's
    /// present speed rather than a fast start.
    private var recent: [(time: Date, done: UInt64)] = []
    mutating func add(_ count: UInt64) {
        done += count
        let now = Date()
        if now.timeIntervalSince(recent.last?.time ?? .distantPast) >= 0.5 { recent.append((now, done)) }
        while recent.count > 2, now.timeIntervalSince(recent[0].time) > 20 { recent.removeFirst() }
    }
    private var recentBytesPerSecond: Double {
        guard let first = recent.first, let last = recent.last, last.time > first.time else { return bytesPerSecond }
        return Double(last.done - first.done) / last.time.timeIntervalSince(first.time)
    }
    var fraction: Double { total == 0 ? 1 : Double(done) / Double(total) }
    private var bytesPerSecond: Double { Double(done) / max(Date().timeIntervalSince(start), 0.001) }
    var speed: String { formatBytes(UInt64(bytesPerSecond)) + "/s" }
    var text: String {
        let rate = recentBytesPerSecond
        var text = "\(formatBytes(done)) of \(formatBytes(total)) at \(formatBytes(UInt64(rate)))/s"
        if Date().timeIntervalSince(start) > 5, rate > 0 {
            let seconds = Double(total - min(done, total)) / rate
            text += seconds < 60 ? ", less than a minute left" : ", about \(Int((seconds / 60).rounded(.up))) min left"
        }
        return text
    }
}
