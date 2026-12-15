import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            switch model.phase {
            case .setup: SetupView(model: model)
            case .working(let progress): WorkingView(model: model, progress: progress)
            case .finished(let ejected): FinishedView(model: model, ejected: ejected)
            case .failed(let message): FailedView(model: model, message: message)
            }
        }
        .padding(24)
        .frame(width: 540)
        .frame(minHeight: 400)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct StepBox<Content: View>: View {
    let number: Int
    let title: String
    let content: Content
    init(_ number: Int, _ title: String, @ViewBuilder content: () -> Content) {
        self.number = number; self.title = title; self.content = content()
    }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(number). \(title)").font(.headline)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }
}

private struct Notice: View {
    let text: String
    let symbol: String
    let color: Color
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).foregroundColor(color).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }
}

struct SetupView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepBox(1, "Choose the Windows ISO") { isoSection }
            StepBox(2, "Choose the USB drive") { driveSection }
            Toggle("Verify the drive afterwards (recommended; takes longer)", isOn: $model.verify)
            HStack {
                Button("Instructions") { AppModel.openInstructions() }
                Spacer()
                Button("Create Bootable USB…") { model.confirming = true }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
                    .disabled(!model.canStart)
            }
        }
        .alert("Erase this USB drive?", isPresented: $model.confirming, presenting: model.selectedDrive) { _ in
            Button("Erase and Create", role: .destructive) { model.start() }
            Button("Cancel", role: .cancel) {}
        } message: { drive in
            Text("Everything on \(drive.title) will be permanently deleted, including \(drive.volumeSummary). This cannot be undone.")
        }
    }

    @ViewBuilder private var isoSection: some View {
        HStack {
            switch model.iso {
            case .none: Text("Drop an .iso file here, or choose one.").foregroundColor(.secondary)
            case .checking(let url), .ready(let url, _, _), .invalid(let url, _):
                Image(systemName: "opticaldisc").accessibilityHidden(true)
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
            }
            Spacer()
            Button("Choose ISO…") { model.chooseISO() }
        }
        .contentShape(Rectangle())
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(model.dropTargeted ? Color.accentColor : .clear, lineWidth: 2))
        .onDrop(of: [.fileURL], isTargeted: $model.dropTargeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.pathExtension.lowercased() == "iso" else { return }
                DispatchQueue.main.async { model.load(url) }
            }
            return true
        }
        switch model.iso {
        case .none:
            Text("Where to download it: click Instructions below.").font(.callout).foregroundColor(.secondary)
        case .checking:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking the ISO…").font(.callout) }
        case .ready(_, let description, let size):
            Notice(text: "\(description). Needs a \(UsbCreator.recommendedSize(for: size)) GB or larger USB drive.",
                   symbol: "checkmark.circle.fill", color: .green)
        case .invalid(_, let message):
            Notice(text: message, symbol: "xmark.octagon.fill", color: .red)
        }
    }

    @ViewBuilder private var driveSection: some View {
        if model.drives.isEmpty {
            Text("No USB drive found. Plug one in and it will appear here.").foregroundColor(.secondary)
        } else {
            Picker("USB drive", selection: $model.selectedDriveID) {
                Text("Select a drive").tag(UInt64?.none)
                ForEach(model.drives) { Text($0.title).tag(UInt64?.some($0.id)) }
            }
            .labelsHidden()
            if let problem = model.sizeProblem {
                Notice(text: problem, symbol: "xmark.octagon.fill", color: .red)
            } else if let drive = model.selectedDrive {
                Notice(text: "Everything on this drive will be erased. It now contains \(drive.volumeSummary).",
                       symbol: "exclamationmark.triangle.fill", color: .orange)
                switch drive.usb {
                case .fast: EmptyView()
                case .slowDrive:
                    Notice(text: "This is a USB 2.0 drive. Writing can take 15 to 60 minutes. A USB 3 drive is much faster.", symbol: "tortoise.fill", color: .orange)
                case .slowPort:
                    Notice(text: "This drive is faster than the port, hub or cable it is connected to. Plug it directly into the Mac.", symbol: "tortoise.fill", color: .orange)
                }
            }
        }
    }
}

struct WorkingView: View {
    @ObservedObject var model: AppModel
    let progress: CreationProgress

    private var stages: [CreationProgress.Stage] {
        progress.plan.filter { $0 != .verifying || model.verify }
    }
    private func isDone(_ stage: CreationProgress.Stage) -> Bool { stage.rawValue < progress.stage.rawValue }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Creating the Windows USB drive").font(.title2.bold())
            VStack(alignment: .leading, spacing: 8) {
                ForEach(stages, id: \.rawValue) { stage in
                    HStack(spacing: 8) {
                        Image(systemName: isDone(stage) ? "checkmark.circle.fill"
                              : stage == progress.stage ? "arrow.right.circle.fill" : "circle")
                            .foregroundColor(isDone(stage) ? .green
                                             : stage == progress.stage ? .accentColor : .secondary)
                        Text(stage.title).fontWeight(stage == progress.stage ? .semibold : .regular)
                            .foregroundColor(stage.rawValue > progress.stage.rawValue ? .secondary : .primary)
                    }
                }
            }
            if let fraction = progress.fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
            Text(progress.detail).font(.callout.monospacedDigit()).foregroundColor(.secondary)
                .lineLimit(1).truncationMode(.middle)
            Text("Keep the drive plugged in. The time left depends on how fast the USB drive can write.").font(.callout)
            Spacer()
            HStack {
                Spacer()
                Button(model.cancelling ? "Cancelling…" : "Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.cancelling || progress.stage == .finishing)
            }
        }
    }
}

struct FinishedView: View {
    @ObservedObject var model: AppModel
    let ejected: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label { Text("Your Windows USB drive is ready").font(.title2.bold()) } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.title)
            }
            Text(ejected ? "It has been ejected, so you can unplug it now. To install Windows on the PC:"
                 : "macOS could not eject it, so eject it in Finder before you unplug it. Then, to install Windows on the PC:")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                Text("1. Plug the drive into the PC while the PC is off.")
                Text("2. Turn the PC on and press its boot menu key repeatedly (usually F12, F9, F8, F11 or Esc).")
                Text("3. Choose the USB drive. If it is listed twice, pick the entry that says UEFI.")
                Text("4. Follow Windows Setup. Back up the PC first: a clean install erases it.")
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            HStack {
                Button("Instructions") { AppModel.openInstructions() }
                Spacer()
                Button("Create Another") { model.reset() }
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
            }
        }
    }
}

struct FailedView: View {
    @ObservedObject var model: AppModel
    let message: String
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label { Text("The USB drive was not created").font(.title2.bold()) } icon: {
                Image(systemName: "xmark.octagon.fill").foregroundColor(.red).font(.title)
            }
            Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            HStack {
                Button("Instructions") { AppModel.openInstructions() }
                Spacer()
                Button("Start Over") { model.reset() }.keyboardShortcut(.defaultAction)
            }
        }
    }
}
