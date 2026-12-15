import Foundation

/// A Windows ISO mounted read-only, checked, and measured.
final class WindowsImage {
    struct Item { let relativePath: String; let size: UInt64 }

    /// FAT32 cannot hold a file of 4 GiB or more.
    static let fat32Limit: UInt64 = 4_294_967_295

    let isoPath: String
    let mountPoint: String
    let description: String
    let directories: [String]
    /// Files that can be copied as they are.
    let files: [Item]
    /// The oversized install.wim, if it has to be split.
    let splitImage: Item?
    /// Whether `splitImage` uses solid compression, which cannot be split
    /// until it has been converted.
    let isSolid: Bool

    var totalBytes: UInt64 { files.reduce(0) { $0 + $1.size } + (splitImage?.size ?? 0) }

    /// Space needed on FAT32: files rounded up to 64 KB clusters, plus room
    /// for the file tables and partition alignment.
    var requiredDriveSize: UInt64 { requiredDriveSize(withImageSize: imageAllowance) }

    func requiredDriveSize(withImageSize imageSize: UInt64) -> UInt64 {
        let cluster: UInt64 = 65_536
        let data = files.reduce(UInt64(0)) { $0 + ($1.size + cluster - 1) / cluster * cluster }
        return data + UInt64(directories.count) * cluster + imageSize + 64 * 1_048_576
    }

    /// Converting a solid image makes it larger; the exact size is only known
    /// afterwards, so allow for growth here and check again then.
    private var imageAllowance: UInt64 {
        let size = splitImage?.size ?? 0
        return isSolid ? size / 2 * 3 : size
    }

    private var detached = false

    static func open(_ isoPath: String, cancel: CancelToken? = nil) throws -> WindowsImage {
        guard FileManager.default.isReadableFile(atPath: isoPath) else {
            throw WinbootError("The ISO file cannot be read. Check that it still exists, and that Winboot may access its folder in System Settings › Privacy & Security › Files and Folders.")
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Winboot-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        do {
            let result = try runCommand("/usr/bin/hdiutil",
                ["attach", "-plist", "-readonly", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", base, isoPath],
                timeout: 180, cancel: cancel)
            guard result.status == 0 else {
                throw WinbootError("macOS could not open this ISO. The download may be incomplete or damaged; download it again from microsoft.com. (\(result.complaint))")
            }
        } catch {
            detach(base)
            throw error
        }
        do { return try WindowsImage(isoPath: isoPath, mountPoint: base) } catch {
            detach(base)
            throw error
        }
    }

    private init(isoPath: String, mountPoint: String) throws {
        self.isoPath = isoPath
        self.mountPoint = mountPoint

        var directories: [String] = [], files: [Item] = []
        guard let walker = FileManager.default.enumerator(atPath: mountPoint) else {
            throw WinbootError("The contents of the ISO cannot be read.")
        }
        while let path = walker.nextObject() as? String {
            let type = walker.fileAttributes?[.type] as? FileAttributeType
            if type == .typeDirectory {
                directories.append(path)
            } else if type == .typeRegular {
                files.append(Item(relativePath: path, size: (walker.fileAttributes?[.size] as? NSNumber)?.uint64Value ?? 0))
            }
        }
        let names = Set(files.map { $0.relativePath.lowercased() })

        guard names.contains(where: { $0.hasSuffix("sources/boot.wim") }),
              let install = files.first(where: { f in
                  ["wim", "esd", "swm"].contains { f.relativePath.lowercased().hasSuffix("sources/install.\($0)") }
              }) else {
            throw WinbootError("This is not a Windows installation ISO. Choose the ISO downloaded from microsoft.com.")
        }
        guard names.contains("efi/boot/bootx64.efi") else {
            if names.contains("efi/boot/bootaa64.efi") {
                throw WinbootError("This is Windows for ARM, which does not run on Intel or AMD PCs. Download the x64 (64-bit) ISO instead.")
            }
            if names.contains("efi/boot/bootia32.efi") {
                throw WinbootError("This is a 32-bit Windows ISO, which modern PCs cannot start from. Download the 64-bit (x64) ISO instead.")
            }
            throw WinbootError("This ISO has no UEFI boot loader, so a PC could not start from it. Windows 8, 10 and 11 (64-bit) are supported.")
        }

        let oversized = files.filter { $0.size >= Self.fat32Limit }
        for item in oversized where item.relativePath != install.relativePath || !item.relativePath.lowercased().hasSuffix(".wim") {
            throw WinbootError("The ISO contains “\(item.relativePath)” (\(formatBytes(item.size))), which is too large for a bootable USB drive and cannot be split. Use an original ISO from microsoft.com.")
        }
        self.splitImage = oversized.first
        self.isSolid = try oversized.first.map { try Wimlib.isSolid(mountPoint + "/" + $0.relativePath) } ?? false
        self.files = files.filter { $0.size < Self.fat32Limit }
        self.directories = directories
        self.description = Self.describe(mountPoint + "/" + install.relativePath)
    }

    /// E.g. "Windows 11 (build 26300), 11 editions".
    private static func describe(_ path: String) -> String {
        guard let wimlib = try? Wimlib.path(),
              let info = try? runCommand(wimlib, ["info", path], timeout: 30), info.status == 0 else { return "Windows" }
        func values(_ key: String) -> [String] {
            info.text.split(separator: "\n").compactMap { line in
                line.hasPrefix(key + ":") ? line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces) : nil
            }
        }
        let names = values("Name")
        guard let first = names.first else { return "Windows" }
        var text = first.split(separator: " ").prefix(first.hasPrefix("Windows Server") ? 3 : 2).joined(separator: " ")
        if names.count == 1 { text = first }
        if let build = values("Build").first { text += " (build \(build))" }
        return names.count > 1 ? text + ", \(names.count) editions" : text
    }

    func close() {
        guard !detached else { return }
        detached = true
        Self.detach(mountPoint)
    }

    deinit { close() }

    static func detach(_ mountPoint: String) {
        if (try? runCommand("/usr/bin/hdiutil", ["detach", mountPoint], timeout: 20))?.status != 0 {
            _ = try? runCommand("/usr/bin/hdiutil", ["detach", "-force", mountPoint], timeout: 20)
        }
        rmdir(mountPoint) // only succeeds once it is an empty, unmounted folder
    }
}

/// Locates and runs the bundled wimlib-imagex.
enum Wimlib {
    /// Solid WIMs carry their own format version, 3584 (0xE00).
    static func isSolid(_ image: String) throws -> Bool {
        let info = try runCommand(try path(), ["info", image], timeout: 60)
        guard info.status == 0 else {
            throw WinbootError("The Windows image in this ISO cannot be read. Download the ISO again. (\(info.complaint))")
        }
        return info.text.range(of: #"(?m)^Version:\s+3584\s*$"#, options: .regularExpression) != nil
    }

    /// Rewrites a solid image in the standard format that can be split.
    static func convert(_ source: String, to destination: String, cancel: CancelToken?, progress: @escaping (Int) -> Void) throws {
        let result = try runCommand(try path(), ["export", source, "all", destination, "--compress=LZX"], cancel: cancel, onOutput: { text in
            if let percent = percentage(in: text) { progress(percent) }
        })
        guard result.status == 0 else {
            throw WinbootError("The Windows image in this ISO could not be converted. Nothing was erased. (\(result.complaint))")
        }
        guard try !isSolid(destination) else { throw WinbootError("The Windows image in this ISO could not be converted. Nothing was erased.") }
    }

    /// Last "(8%)" in wimlib's progress output.
    static func percentage(in text: String) -> Int? {
        text.range(of: #"\((\d+)%\)"#, options: [.regularExpression, .backwards]).flatMap { Int(text[$0].filter(\.isNumber)) }
    }

    static func path() throws -> String {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/wimlib-imagex").path,
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                .appendingPathComponent("wimlib/wimlib-imagex").path, // development builds
        ]
        guard let found = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw WinbootError("A part of Winboot is missing. Reinstall it from the .dmg file.")
        }
        return found
    }
}
