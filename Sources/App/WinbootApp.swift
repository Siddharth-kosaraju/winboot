import SwiftUI

@main
struct WinbootApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup("Winboot \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")") {
            ContentView(model: delegate.model)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Choose ISO…") { delegate.model.chooseISO() }.keyboardShortcut("o")
            }
            CommandGroup(replacing: .help) {
                Button("Winboot Instructions") { AppModel.openInstructions() }
                Button("Licenses") {
                    TextWindow.show(title: "wimlib license (GNU GPL 3)", resource: "Licenses/COPYING", extension: "GPLv3")
                }
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationWillFinishLaunching(_ notification: Notification) {
        Privacy.prepare()
    }

    func applicationWillTerminate(_ notification: Notification) {
        for window in NSApp.windows {
            window.isRestorable = false
            window.setFrameAutosaveName("")
        }
        Privacy.eraseOwnFiles()
        Privacy.eraseAfterExit()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !model.isWorking }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isWorking else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Winboot is still creating the USB drive"
        alert.informativeText = "Wait for it to finish, or cancel it in the Winboot window before quitting."
        alert.runModal()
        return .terminateCancel
    }
}
