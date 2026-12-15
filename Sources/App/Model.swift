import AppKit
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    enum IsoState {
        case none
        case checking(URL)
        case ready(URL, description: String, requiredSize: UInt64)
        case invalid(URL, String)
    }
    enum Phase {
        case setup
        case working(CreationProgress)
        case finished(ejected: Bool)
        case failed(String)
    }

    @Published var iso: IsoState = .none
    @Published var drives: [Drive] = []
    @Published var selectedDriveID: UInt64?
    @Published var verify = true
    @Published var phase: Phase = .setup
    @Published var confirming = false
    @Published var cancelling = false
    @Published var dropTargeted = false

    private var cancelToken: CancelToken?
    private var timer: Timer?
    private var scanning = false

    init() {
        refreshDrives()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshDrives() }
        }
    }

    var selectedDrive: Drive? { drives.first { $0.id == selectedDriveID } }
    var isWorking: Bool { if case .working = phase { return true }; return false }

    var sizeProblem: String? {
        guard let drive = selectedDrive, case .ready(_, _, let required) = iso else { return nil }
        return UsbCreator.sizeProblem(drive: drive, requiredSize: required)
    }
    var canStart: Bool {
        guard selectedDrive != nil, case .ready = iso else { return false }
        return sizeProblem == nil
    }

    // MARK: Choosing

    func chooseISO() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Windows ISO"
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { load(url) }
    }

    func load(_ url: URL) {
        guard !isWorking else { return }
        iso = .checking(url)
        DispatchQueue.global(qos: .userInitiated).async {
            let state: IsoState
            do {
                let image = try WindowsImage.open(url.path)
                state = .ready(url, description: image.description, requiredSize: image.requiredDriveSize)
                image.close()
            } catch {
                state = .invalid(url, error.localizedDescription)
            }
            DispatchQueue.main.async {
                // Ignore the result if another ISO was picked meanwhile.
                if case .checking(let current) = self.iso, current == url { self.iso = state }
            }
        }
    }

    func refreshDrives() {
        guard !isWorking, !scanning else { return }
        scanning = true
        var isoPath: String?
        if case .ready(let url, _, _) = iso { isoPath = url.path }
        DispatchQueue.global(qos: .utility).async {
            let found = DriveScanner.scan(excludingPath: isoPath)
            DispatchQueue.main.async {
                self.scanning = false
                // Keep the list steady while the person is confirming.
                guard !self.isWorking, !self.confirming, found != self.drives else { return }
                self.drives = found
                if self.selectedDrive == nil { self.selectedDriveID = nil }
            }
        }
    }

    // MARK: Creating

    func start() {
        guard canStart, let drive = selectedDrive, case .ready(let url, _, _) = iso else { return }
        let token = CancelToken()
        cancelToken = token
        cancelling = false
        phase = .working(CreationProgress(stage: .preparing, fraction: nil, detail: "Starting…"))

        var options = UsbCreator.Options()
        options.verify = verify
        let throttle = Throttle()
        let creator = UsbCreator(isoPath: url.path, drive: drive, options: options, cancel: token,
            progress: { update in
                guard throttle.allow(update) else { return }
                DispatchQueue.main.async { if self.isWorking { self.phase = .working(update) } }
            },
            log: { _ in }) // the app keeps no log

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Phase
            do { outcome = .finished(ejected: try creator.run()) } catch is CancelledError {
                outcome = .failed("You cancelled. If writing to the USB drive had already started, it is incomplete and cannot be used to install Windows until you create it again.")
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            DispatchQueue.main.async {
                self.phase = outcome
                self.cancelToken = nil
                NSApp.requestUserAttention(.informationalRequest)
                self.refreshDrives()
            }
        }
    }

    func cancel() {
        cancelling = true
        cancelToken?.cancel()
    }

    func reset() {
        phase = .setup
        selectedDriveID = nil
        refreshDrives()
    }

    // MARK: Help

    static func openInstructions() {
        TextWindow.show(title: "How to use Winboot", resource: "How to use Winboot", extension: "txt")
    }
}

/// Limits progress updates to about ten a second, always passing stage changes.
final class Throttle: @unchecked Sendable {
    private var last = Date.distantPast
    private var stage: CreationProgress.Stage?
    private let lock = NSLock()
    func allow(_ p: CreationProgress) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard p.stage != stage || Date().timeIntervalSince(last) > 0.1 else { return false }
        stage = p.stage; last = Date()
        return true
    }
}
