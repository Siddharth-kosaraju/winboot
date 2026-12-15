import Foundation
import IOKit
import IOKit.storage

/// A whole physical drive that can safely be offered for erasing.
struct Drive: Identifiable, Hashable {
    /// IORegistry entry ID. Unlike "disk5", it is never reused for another
    /// device, so it proves we erase the drive that was chosen.
    let id: UInt64
    let bsdName: String
    let model: String
    let size: UInt64
    let volumes: [String]
    var usb = USBSpeed.fast

    enum USBSpeed {
        case fast
        /// The drive itself is USB 2.0 or older.
        case slowDrive
        /// A faster drive held back by a USB 2.0 port, hub or cable.
        case slowPort
    }

    var title: String { "\(model) — \(formatBytes(size)) (\(bsdName))" }
    var volumeSummary: String {
        volumes.isEmpty ? "no readable volumes" : volumes.map { "“\($0)”" }.joined(separator: ", ")
    }
}

/// Lists drives straight from the I/O registry, which stays responsive even
/// when `diskutil` hangs on a misbehaving drive.
enum DriveScanner {
    /// - Parameter includeDiskImages: for tests only; the app never sets it.
    static func scan(includeDiskImages: Bool = false, excludingPath: String? = nil) -> [Drive] {
        // Never offer the disk macOS runs from, even if it is an external USB
        // disk, nor the disk holding the chosen ISO.
        var excluded = wholeDisks(backing: "/").union(wholeDisks(backing: "/System/Volumes/Data"))
        if let path = excludingPath { excluded.formUnion(wholeDisks(backing: path)) }

        var volumesByDisk: [String: [String]] = [:]
        for mount in mountedVolumes() {
            for disk in wholeDisks(ofBSDName: mount.bsdName) {
                volumesByDisk[disk, default: []].append(URL(fileURLWithPath: mount.path).lastPathComponent)
            }
        }

        let match = IOServiceMatching(kIOMediaClass) as NSMutableDictionary
        match[kIOMediaWholeKey] = true
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var drives: [Drive] = []
        while case let media = IOIteratorNext(iterator), media != 0 {
            defer { IOObjectRelease(media) }
            guard let name = property(media, kIOBSDNameKey) as? String,
                  let size = (property(media, kIOMediaSizeKey) as? NSNumber)?.uint64Value, size > 0,
                  (property(media, kIOMediaWritableKey) as? Bool) == true,
                  !excluded.contains(name),
                  // Synthesized APFS containers are also "whole" media; skip
                  // them by accepting only disks that are their own backing.
                  wholeDisks(ofMedia: media) == [name],
                  let proto = inherited(media, "Protocol Characteristics") as? [String: Any]
            else { continue }

            let bus = proto["Physical Interconnect"] as? String
            let location = proto["Physical Interconnect Location"] as? String
            let isUSB = bus == "USB" && location == "External"
            let isImage = bus == "Virtual Interface" && location == "File"
            guard isUSB || (includeDiskImages && isImage) else { continue }

            let device = inherited(media, "Device Characteristics") as? [String: Any]
            let model = [device?["Vendor Name"], device?["Product Name"]]
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(media, &id)
            drives.append(Drive(id: id, bsdName: name, model: model.isEmpty ? "USB drive" : model,
                                size: size, volumes: (volumesByDisk[name] ?? []).sorted(), usb: usbSpeed(of: media)))
        }
        return drives.sorted { $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending }
    }

    private static func usbSpeed(of media: io_registry_entry_t) -> Drive.USBSpeed {
        // The first USB device above the media is the drive itself.
        guard let link = (inherited(media, "UsbLinkSpeed") as? NSNumber)?.uint64Value, link <= 480_000_000 else { return .fast }
        // Drives that can do more announce USB 2.1 or later on a slow port.
        let version = (inherited(media, "bcdUSB") as? NSNumber)?.intValue ?? 0x0200
        return version > 0x0200 ? .slowPort : .slowDrive
    }

    struct Mount { let bsdName: String; let path: String }

    static func mountedVolumes() -> [Mount] {
        var buffer: UnsafeMutablePointer<statfs>?
        // MNT_NOWAIT: use cached data rather than querying a stuck drive.
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        defer { free(buffer) }
        guard count > 0, let buffer else { return [] }
        return (0..<Int(count)).compactMap { i in
            let (from, on) = names(of: buffer[i])
            guard from.hasPrefix("/dev/") else { return nil }
            return Mount(bsdName: String(from.dropFirst(5)), path: on)
        }
    }

    static func mountPoint(ofBSDName name: String) -> String? {
        mountedVolumes().first { $0.bsdName == name }?.path
    }

    private static func names(of fs: statfs) -> (from: String, on: String) {
        var fs = fs
        let from = withUnsafeBytes(of: &fs.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let on = withUnsafeBytes(of: &fs.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return (from, on)
    }

    /// Physical whole disks that hold the file system containing `path`.
    private static func wholeDisks(backing path: String) -> Set<String> {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return [] }
        let from = names(of: fs).from
        guard from.hasPrefix("/dev/") else { return [] }
        return wholeDisks(ofBSDName: String(from.dropFirst(5)))
    }

    private static func wholeDisks(ofBSDName name: String) -> Set<String> {
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
        guard media != 0 else { return [] }
        defer { IOObjectRelease(media) }
        return wholeDisks(ofMedia: media)
    }

    /// Walks up to the topmost whole media, passing through APFS containers.
    private static func wholeDisks(ofMedia media: io_registry_entry_t) -> Set<String> {
        var found: String?
        var iterator: io_iterator_t = 0
        func consider(_ entry: io_registry_entry_t) {
            if IOObjectConformsTo(entry, kIOMediaClass) != 0,
               (property(entry, kIOMediaWholeKey) as? Bool) == true,
               let name = property(entry, kIOBSDNameKey) as? String { found = name }
        }
        consider(media)
        guard IORegistryEntryCreateIterator(media, kIOServicePlane,
                                            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents),
                                            &iterator) == KERN_SUCCESS else { return found.map { [$0] } ?? [] }
        defer { IOObjectRelease(iterator) }
        while case let parent = IOIteratorNext(iterator), parent != 0 {
            consider(parent)
            IOObjectRelease(parent)
        }
        return found.map { [$0] } ?? []
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func inherited(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntrySearchCFProperty(entry, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                        IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
    }
}
