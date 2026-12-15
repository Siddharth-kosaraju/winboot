import Foundation

/// An error whose message is written for the person using the app.
struct WinbootError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct CancelledError: LocalizedError {
    var errorDescription: String? { "Cancelled." }
}

/// Thread-safe cancel switch shared between the interface and the worker.
final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func cancel() { lock.lock(); flag = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func check() throws { if isCancelled { throw CancelledError() } }
}

func formatBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

struct CommandResult {
    let status: Int32
    let stdout: Data
    let stderr: Data
    var text: String { String(decoding: stdout, as: UTF8.self) }
    /// Last meaningful thing the command said, for error messages.
    var complaint: String {
        for data in [stderr, stdout] {
            let lines = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !lines.isEmpty { return lines.suffix(3).joined(separator: " ") }
        }
        return "exit code \(status)"
    }
}

/// Runs a command and waits for it. Stops it on cancel or timeout, and never
/// blocks for good on a process stuck talking to an unresponsive drive.
@discardableResult
func runCommand(_ path: String, _ arguments: [String],
                timeout: TimeInterval? = nil,
                cancel: CancelToken? = nil,
                onOutput: ((String) -> Void)? = nil,
                onTick: (() -> Void)? = nil) throws -> CommandResult {
    final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
        var value: Data { lock.lock(); defer { lock.unlock() }; return data }
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    // Fixed locale, because some output is parsed.
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8",
                           "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
    process.standardInput = FileHandle.nullDevice
    let outPipe = Pipe(), errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe

    let out = Buffer(), err = Buffer()
    let readers = DispatchGroup()
    for (pipe, buffer) in [(outPipe, out), (errPipe, err)] {
        readers.enter()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                readers.leave()
            } else {
                buffer.append(chunk)
                onOutput?(String(decoding: chunk, as: UTF8.self))
            }
        }
    }

    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()

    let start = Date()
    while finished.wait(timeout: .now() + 0.25) == .timedOut {
        onTick?()
        let timedOut = timeout.map { Date().timeIntervalSince(start) > $0 } ?? false
        let cancelled = cancel?.isCancelled ?? false
        guard timedOut || cancelled else { continue }
        process.terminate()
        if finished.wait(timeout: .now() + 3) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = finished.wait(timeout: .now() + 2)
        }
        if cancelled { throw CancelledError() }
        let name = URL(fileURLWithPath: path).lastPathComponent
        throw WinbootError("macOS’s “\(name)” tool did not respond in time. Unplug the USB drive, plug it back in (try another port), and start again.")
    }
    _ = readers.wait(timeout: .now() + 5)
    return CommandResult(status: process.terminationStatus, stdout: out.value, stderr: err.value)
}
