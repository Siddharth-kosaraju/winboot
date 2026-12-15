// Development tool for testing the engine without the interface. Not shipped.
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1)
}
var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i); return true
}
let images = flag("--allow-disk-images"), noVerify = flag("--no-verify"), noEject = flag("--no-eject"), direct = flag("--direct")
let cancelAfter = args.firstIndex(of: "--cancel-at").map { i -> String in defer { args.removeSubrange(i...(i + 1)) }; return args[i + 1] }

do {
    switch args.first {
    case "list":
        for d in DriveScanner.scan(includeDiskImages: images) { print(d.bsdName, d.size, d.model, d.volumeSummary, d.usb, separator: "\t") }
    case "inspect" where args.count == 2:
        let image = try WindowsImage.open(args[1])
        print(image.description)
        print("needs \(formatBytes(image.requiredDriveSize)); files \(image.files.count); split \(image.splitImage?.relativePath ?? "no"); solid \(image.isSolid)")
        image.close()
    case "convert" where args.count == 3:
        print("solid:", try Wimlib.isSolid(args[1]))
        try Wimlib.convert(args[1], to: args[2], cancel: nil) { print("\($0)%", terminator: " ") }
        print("\nsolid after:", try Wimlib.isSolid(args[2]))
    case "create" where args.count == 3:
        guard let drive = DriveScanner.scan(includeDiskImages: images, excludingPath: args[1]).first(where: { $0.bsdName == args[2] }) else {
            fail("\(args[2]) is not an eligible drive")
        }
        // Real drives are erased only through the app, which asks first.
        guard images, drive.model.contains("Disk Image") else { fail("the development tool only writes to disk images") }
        let token = CancelToken()
        var last = ""
        let creator = UsbCreator(isoPath: args[1], drive: drive,
            options: .init(verify: !noVerify, eject: !noEject, allowDiskImages: true, forceDirect: direct), cancel: token,
            progress: { p in
                let line = "\(p.stage) \(p.fraction.map { String(Int($0 * 10) * 10) + "%" } ?? "")"
                if line != last { last = line; print(line, "|", p.detail) }
                if cancelAfter == "\(p.stage)", (p.fraction ?? 1) > 0.2 { token.cancel() }
            }, log: { print("LOG", $0) })
        _ = try creator.run()
    default:
        fail("usage: winboot-dev list | inspect ISO | create ISO diskN  [--allow-disk-images] [--no-verify] [--no-eject] [--cancel-at STAGE]")
    }
} catch { fail("error: \(error.localizedDescription)") }
