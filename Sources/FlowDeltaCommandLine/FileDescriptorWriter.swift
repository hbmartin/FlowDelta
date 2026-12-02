import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// The process's `SIGPIPE` disposition.
package enum BrokenPipeSignal {
    private static let ignored: Void = {
        _ = signal(SIGPIPE, SIG_IGN)
    }()

    /// Ignores `SIGPIPE` for the rest of the process, so a write to a closed pipe fails with `EPIPE` instead of
    /// stopping the process. Only the first call changes anything; the disposition is never restored.
    package static func ignore() {
        ignored
    }
}

/// Writes whole buffers to file descriptors.
enum FileDescriptorWriter {
    /// Writes every byte of `data`, retrying partial and interrupted writes and waiting for a non-blocking descriptor
    /// to accept more. A closed reader ends the write with ``OutputWriterError/brokenPipe``.
    static func write(_ data: Data, to descriptor: Int32) throws {
        BrokenPipeSignal.ignore()
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = systemWrite(descriptor, base + offset, buffer.count - offset)
                if written >= 0 {
                    offset += written
                    continue
                }
                let code = errno
                switch code {
                case EINTR:
                    continue
                case EAGAIN:
                    waitUntilWritable(descriptor)
                case EPIPE:
                    throw OutputWriterError.brokenPipe
                default:
                    throw OutputWriterError.writeFailed(code: code)
                }
            }
        }
    }

    /// Blocks until `descriptor` can take more bytes, it fails, or a signal interrupts the wait.
    private static func waitUntilWritable(_ descriptor: Int32) {
        var request = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        _ = poll(&request, 1, -1)
    }

    private static func systemWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
            Darwin.write(descriptor, buffer, count)
        #elseif canImport(Glibc)
            Glibc.write(descriptor, buffer, count)
        #else
            Musl.write(descriptor, buffer, count)
        #endif
    }
}
