import AppKit

/// Winboot keeps no settings, history or logs. AppKit still saves a few things
/// for every app (window position, last folder in the open panel); this deletes
/// them. Only files that belong to Winboot itself are ever touched.
enum Privacy {
    private static let bundleID = "app.winboot.Winboot"

    static func prepare() {
        // Kept in memory only: no saved windows, no recent items.
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false, "NSRecentDocumentsLimit": 0])
        removeAbandonedMounts()
        eraseOwnFiles()
    }

    static func eraseOwnFiles() {
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        CFPreferencesAppSynchronize(bundleID as CFString)
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for path in ["Preferences/\(bundleID).plist", "Saved Application State/\(bundleID).savedState",
                     "Caches/\(bundleID)", "HTTPStorages/\(bundleID)"] {
            try? FileManager.default.removeItem(at: library.appendingPathComponent(path))
        }
        // Crash reports macOS wrote about Winboot, which it could share with Apple.
        let reports = library.appendingPathComponent("Logs/DiagnosticReports")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: reports.path)) ?? []
        where name.hasSuffix(".ips") && (name.hasPrefix("Winboot-") || name.hasPrefix("wimlib-imagex-")) {
            try? FileManager.default.removeItem(at: reports.appendingPathComponent(name))
        }
    }

    /// The macOS preferences service writes an empty settings file back a moment
    /// after the app exits, so a short-lived helper removes it once that is done.
    static func eraseAfterExit() {
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(bundleID).plist").path
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "for i in 1 2 3 4 5 6; do sleep 2; /bin/rm -f -- \"$1\"; done", "sh", file]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try? helper.run()
    }

    /// Cleans up temporary files and ISOs left mounted if Winboot was force-quit.
    private static func removeAbandonedMounts() {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard others.allSatisfy({ $0.processIdentifier == ProcessInfo.processInfo.processIdentifier }) else { return }
        let temp = FileManager.default.temporaryDirectory.path
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temp)) ?? []
        where name.hasPrefix("Winboot-") && UUID(uuidString: String(name.dropFirst(8))) != nil {
            WindowsImage.detach(temp + "/" + name)
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temp)) ?? []
        where name.hasPrefix("Winboot-work-") && UUID(uuidString: String(name.dropFirst(13))) != nil {
            try? FileManager.default.removeItem(atPath: temp + "/" + name)
        }
    }
}

/// Shows bundled text inside Winboot, because opening it in another app would
/// add it to that app's recent files.
@MainActor
enum TextWindow {
    private static var windows: [String: NSWindow] = [:]

    static func show(title: String, resource: String, extension ext: String?) {
        if let window = windows[resource] { window.makeKeyAndOrderFront(nil); return }
        guard let url = Bundle.main.url(forResource: resource, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.string = text
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.isEditable = false
            view.textContainerInset = NSSize(width: 14, height: 14)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 620),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.contentView = scroll
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        windows[resource] = window
    }
}
