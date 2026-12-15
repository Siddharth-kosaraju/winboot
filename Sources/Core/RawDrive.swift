import Foundation

/// Direct access to a whole USB drive, for writing it in one continuous pass.
/// The open descriptor belongs to that physical device: if the drive is
/// swapped, writes fail instead of reaching the new one.
final class RawDrive {
    private let fd: Int32
    private static let chunk = 4 * 1_048_576
    static let alignment = UInt64(1_048_576)

    /// Opens the (already unmounted) drive. macOS asks for an administrator's
    /// password, in its own window; Winboot never sees it.
    init(bsdName: String, expectedSize: UInt64, cancel: CancelToken) throws {
        let path = "/dev/r" + bsdName
        var descriptor = open(path, O_RDWR)
        if descriptor < 0, errno == EACCES || errno == EPERM {
            descriptor = try Self.authorizedOpen(path, cancel: cancel)
        }
        guard descriptor >= 0 else {
            throw WinbootError(errno == EBUSY
                ? "The USB drive is in use. Close any files, apps or Terminal windows using it and try again. Nothing was erased."
                : "The USB drive could not be opened (\(String(cString: strerror(errno)))). It may be write-protected. Nothing was erased.")
        }
        fd = descriptor
        var blockSize: UInt32 = 0, blockCount: UInt64 = 0
        // DKIOCGETBLOCKSIZE and DKIOCGETBLOCKCOUNT, which Swift cannot import.
        guard ioctl(fd, 0x4004_6418, &blockSize) == 0, ioctl(fd, 0x4008_6419, &blockCount) == 0,
              UInt64(blockSize) * blockCount == expectedSize else {
            throw WinbootError("The USB drive changed since you chose it. Nothing was erased. Choose the drive again.")
        }
    }

    deinit { close(fd) }

    /// Gets a descriptor from macOS's `authopen`, which shows the password prompt.
    private static func authorizedOpen(_ path: String, cancel: CancelToken) throws -> Int32 {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw WinbootError("The USB drive could not be opened. Nothing was erased.") }
        defer { close(sockets[0]) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
        process.arguments = ["-stdoutpipe", "-o", String(O_RDWR), path]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: false)
        do { try process.run() } catch { close(sockets[1]); throw error }
        close(sockets[1]) // so reading ends if authopen exits without sending

        while true {
            var waiter = pollfd(fd: sockets[0], events: Int16(POLLIN), revents: 0)
            if poll(&waiter, 1, 250) > 0 { break }
            if cancel.isCancelled { process.terminate(); throw CancelledError() }
        }
        let received = receiveDescriptor(from: sockets[0])
        process.waitUntilExit()
        guard let received else {
            throw WinbootError("macOS did not give Winboot permission to write to the USB drive. An administrator’s password is needed. Nothing was erased.")
        }
        return received
    }

    /// Reads one descriptor sent with SCM_RIGHTS.
    static func receiveDescriptor(from socket: Int32) -> Int32? {
        var byte = [UInt8](repeating: 0, count: 64)
        let controlSize = 64
        let control = UnsafeMutableRawPointer.allocate(byteCount: controlSize, alignment: 8)
        control.initializeMemory(as: UInt8.self, repeating: 0, count: controlSize)
        defer { control.deallocate() }
        return byte.withUnsafeMutableBytes { data in
            var vector = iovec(iov_base: data.baseAddress, iov_len: data.count)
            return withUnsafeMutablePointer(to: &vector) { vectorPointer in
                var message = msghdr()
                message.msg_iov = vectorPointer
                message.msg_iovlen = 1
                message.msg_control = control
                message.msg_controllen = socklen_t(controlSize)
                guard recvmsg(socket, &message, 0) >= 0, Int(message.msg_controllen) >= MemoryLayout<cmsghdr>.size + 4 else { return nil }
                let header = control.load(as: cmsghdr.self)
                guard header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS else { return nil }
                return control.load(fromByteOffset: MemoryLayout<cmsghdr>.size, as: Int32.self)
            }
        }
    }

    /// Writes the extents of `image` in ascending order. The first chunk, with
    /// the partition table, is blanked now and written last, so an interrupted
    /// drive never passes for a finished one.
    ///
    /// Chunks that are already correct, say from a run that was interrupted, are
    /// skipped, as sticks read several times faster than they write. Returns the
    /// number of bytes skipped.
    func write(_ image: DriveImage, extents: [DriveImage.Extent], cancel: CancelToken, advance: (UInt64) -> Void) throws -> UInt64 {
        let source = try openImage(image)
        defer { close(source) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.chunk, alignment: 16_384)
        defer { buffer.deallocate() }
        memset(buffer, 0, Self.chunk)
        try transfer(writing: true, buffer, Self.chunk, at: 0)
        // Clears a leftover backup GPT at the end of the drive.
        let tail = Int(Self.alignment)
        try transfer(writing: true, buffer, tail, at: image.size - UInt64(tail))

        let existing = UnsafeMutableRawPointer.allocate(byteCount: Self.chunk, alignment: 16_384)
        defer { existing.deallocate() }
        var skipped: UInt64 = 0
        // Compare while chunks keep matching; once they stop, look only now
        // and then, so a drive with other contents costs almost nothing.
        var misses = 0
        for (index, (offset, count)) in Self.chunks(extents).enumerated() where offset != 0 {
            try cancel.check()
            try Self.readImage(source, buffer, count, at: offset)
            if misses < 8 || index % 64 == 0 {
                if pread(fd, existing, count, off_t(offset)) == count, memcmp(buffer, existing, count) == 0 {
                    misses = 0
                    skipped += UInt64(count)
                    advance(UInt64(count))
                    continue
                }
                misses += 1
            }
            try transfer(writing: true, buffer, count, at: offset)
            advance(UInt64(count))
        }
        let (_, first) = Self.chunks(extents)[0]
        try Self.readImage(source, buffer, first, at: 0)
        try transfer(writing: true, buffer, first, at: 0)
        advance(UInt64(first))
        // DKIOCSYNCHRONIZECACHE; sticks without a cache may not support it.
        _ = ioctl(fd, 0x2000_6416)
        return skipped
    }

    /// Reads everything back from the drive itself and compares it.
    func verify(_ image: DriveImage, extents: [DriveImage.Extent], cancel: CancelToken, advance: (UInt64) -> Void) throws {
        let source = try openImage(image)
        defer { close(source) }
        let expected = UnsafeMutableRawPointer.allocate(byteCount: Self.chunk, alignment: 16_384)
        let actual = UnsafeMutableRawPointer.allocate(byteCount: Self.chunk, alignment: 16_384)
        defer { expected.deallocate(); actual.deallocate() }
        for (offset, count) in Self.chunks(extents) {
            try cancel.check()
            try Self.readImage(source, expected, count, at: offset)
            try transfer(writing: false, actual, count, at: offset)
            guard memcmp(expected, actual, count) == 0 else {
                throw WinbootError("The USB drive did not store the data correctly. It is probably faulty; use another one.")
            }
            advance(UInt64(count))
        }
    }

    private static func chunks(_ extents: [DriveImage.Extent]) -> [(UInt64, Int)] {
        extents.flatMap { extent in
            stride(from: extent.offset, to: extent.end, by: chunk).map { ($0, Int(min(UInt64(chunk), extent.end - $0))) }
        }
    }

    private func openImage(_ image: DriveImage) throws -> Int32 {
        let source = open(image.path, O_RDONLY)
        guard source >= 0 else { throw WinbootError("The temporary drive image is missing. Try again.") }
        return source
    }

    private static func readImage(_ source: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, at offset: UInt64) throws {
        var done = 0
        while done < count {
            let n = pread(source, buffer + done, count - done, off_t(offset) + off_t(done))
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw WinbootError("The temporary drive image could not be read. Try again.") }
            done += n
        }
    }

    private func transfer(writing: Bool, _ buffer: UnsafeMutableRawPointer, _ count: Int, at offset: UInt64) throws {
        var done = 0
        while done < count {
            let position = off_t(offset) + off_t(done)
            let n = writing ? pwrite(fd, buffer + done, count - done, position) : pread(fd, buffer + done, count - done, position)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else {
                throw WinbootError(writing
                    ? "Writing to the USB drive failed. It was unplugged, is write-protected, or is faulty. Try another port or drive."
                    : "The USB drive could not be read back. It was unplugged or is faulty. Try another port or drive.")
            }
            done += n
        }
    }
}
