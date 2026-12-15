import Foundation

/// A complete copy of what the USB drive should contain, built on the Mac's
/// own disk. Copying hundreds of files straight to a USB stick makes macOS
/// rewrite the file tables over and over in tiny pieces, which sticks are very
/// slow at. Built here first, it can go to the stick in one continuous pass.
final class DriveImage {
    struct Extent { var offset: UInt64; var length: UInt64; var end: UInt64 { offset + length } }

    static let sector: UInt64 = 512
    static let partitionStart: UInt64 = 2048 * sector // 1 MiB, as Windows aligns it
    private static let clusterSize = 32_768

    let path: String
    let size: UInt64
    let mountPoint: String
    private var device: String?

    /// `size` is the size of the real drive, so the file system fills it. The
    /// file is sparse: it occupies only what is written into it.
    init(folder: String, size: UInt64, volumeName: String) throws {
        self.path = folder + "/drive.img"
        self.size = size / Self.sector * Self.sector
        self.mountPoint = folder + "/volume"
        try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)

        let fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw Self.failure("create", errno) }
        defer { Darwin.close(fd) }
        guard ftruncate(fd, off_t(self.size)) == 0 else { throw Self.failure("create", errno) }
        var mbr = Self.partitionTable(sectors: self.size / Self.sector)
        guard pwrite(fd, &mbr, mbr.count, 0) == mbr.count else { throw Self.failure("create", errno) }

        do {
            let partition = try attach(["-nomount"]) + "s1"
            let format = try runCommand("/sbin/newfs_msdos",
                ["-F", "32", "-b", String(Self.clusterSize), "-o", "2048", "-v", volumeName, "/dev/r" + partition], timeout: 120)
            guard format.status == 0 else { throw WinbootError("The drive image could not be formatted. Nothing was erased. (\(format.complaint))") }
            try detach()
            _ = try attach(["-nobrowse", "-mountpoint", mountPoint])
            guard DriveScanner.mountedVolumes().contains(where: { $0.bsdName == device! + "s1" }) else {
                throw WinbootError("The drive image could not be opened. Nothing was erased.")
            }
        } catch {
            try? detach()
            throw error
        }
    }

    deinit { try? detach() }

    /// One FAT32 (LBA) partition over the whole drive, marked active.
    private static func partitionTable(sectors: UInt64) -> [UInt8] {
        var mbr = [UInt8](repeating: 0, count: 512)
        func put32(_ value: UInt32, at offset: Int) { for i in 0..<4 { mbr[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(i))) } }
        put32(UInt32.random(in: 1...UInt32.max), at: 440) // disk signature
        mbr[446] = 0x80
        mbr.replaceSubrange(447...449, with: [0xFE, 0xFF, 0xFF]) // CHS unused; LBA counts
        mbr[450] = 0x0C
        mbr.replaceSubrange(451...453, with: [0xFE, 0xFF, 0xFF])
        let start = partitionStart / sector
        put32(UInt32(start), at: 454)
        put32(UInt32(min(sectors - start, UInt64(UInt32.max))), at: 458)
        mbr[510] = 0x55; mbr[511] = 0xAA
        return mbr
    }

    private func attach(_ options: [String]) throws -> String {
        let result = try runCommand("/usr/bin/hdiutil",
            ["attach", "-plist", "-noverify", "-noautoopen", "-imagekey", "diskimage-class=CRawDiskImage"] + options + [path], timeout: 120)
        guard result.status == 0,
              let plist = try PropertyListSerialization.propertyList(from: result.stdout, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let whole = entities.compactMap({ ($0["dev-entry"] as? String)?.replacingOccurrences(of: "/dev/", with: "") })
                  .min(by: { $0.count < $1.count }),
              whole.range(of: #"^disk\d+$"#, options: .regularExpression) != nil
        else { throw WinbootError("The drive image could not be opened. Nothing was erased. (\(result.complaint))") }
        device = whole
        return whole
    }

    func detach() throws {
        guard let current = device else { return }
        sync()
        var result = try runCommand("/usr/bin/hdiutil", ["detach", current], timeout: 120)
        for _ in 0..<5 where result.status != 0 {
            Thread.sleep(forTimeInterval: 1)
            result = try runCommand("/usr/bin/hdiutil", ["detach", current], timeout: 120)
        }
        guard result.status == 0 else { throw WinbootError("The drive image could not be closed. Nothing was erased. (\(result.complaint))") }
        device = nil
    }

    /// The parts of the drive that matter, in order: everything up to the first
    /// data cluster, then the clusters the file tables mark as used. Read from
    /// the tables themselves, because a hole in the sparse file may still be a
    /// used cluster that has to be zero on the drive.
    func usedExtents(alignedTo alignment: UInt64) throws -> [Extent] {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw Self.failure("read", errno) }
        defer { Darwin.close(fd) }
        func bytes(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
            var buffer = [UInt8](repeating: 0, count: count)
            guard pread(fd, &buffer, count, off_t(offset)) == count else { throw Self.failure("read", errno) }
            return buffer
        }
        let boot = try bytes(Self.partitionStart, 512)
        func le(_ at: Int, _ n: Int) -> UInt64 { (0..<n).reduce(0) { $0 | UInt64(boot[at + $1]) << UInt64(8 * $1) } }
        let sectorSize = le(11, 2), perCluster = le(13, 1), reserved = le(14, 2), tables = le(16, 1)
        let total = le(32, 4), tableSectors = le(36, 4)
        guard sectorSize == Self.sector, perCluster > 0, tables > 0, tableSectors > 0, boot[510] == 0x55, boot[511] == 0xAA else {
            throw WinbootError("The drive image is not valid. Nothing was erased.")
        }
        let cluster = perCluster * sectorSize
        let dataStart = Self.partitionStart + (reserved + tables * tableSectors) * sectorSize
        let clusters = (total - reserved - tables * tableSectors) / perCluster
        let table = try bytes(Self.partitionStart + reserved * sectorSize, Int(tableSectors * sectorSize))

        var extents = [Extent(offset: 0, length: (dataStart + alignment - 1) / alignment * alignment)]
        table.withUnsafeBytes { raw in
            let entries = raw.bindMemory(to: UInt32.self)
            for n in 0..<Int(clusters) where UInt32(littleEndian: entries[n + 2]) & 0x0FFF_FFFF != 0 {
                let start = dataStart + UInt64(n) * cluster
                let from = start / alignment * alignment
                let to = min((start + cluster + alignment - 1) / alignment * alignment, size)
                if from <= extents[extents.count - 1].end {
                    extents[extents.count - 1].length = max(extents[extents.count - 1].end, to) - extents[extents.count - 1].offset
                } else {
                    extents.append(Extent(offset: from, length: to - from))
                }
            }
        }
        return extents
    }

    private static func failure(_ verb: String, _ code: Int32) -> WinbootError {
        WinbootError("Winboot could not \(verb) its temporary drive image on this Mac (\(String(cString: strerror(code)))). Nothing was erased.")
    }
}
