import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Where one rendered output goes.
enum OutputDestination: Hashable {
    case standardOutput
    case file(path: String)
}

/// Text rendered for one destination.
struct RenderedOutput: Hashable {
    let text: String
    let destination: OutputDestination
}

/// The reason an output could not be written.
enum OutputWriterError: Error, Equatable, CustomStringConvertible {
    /// The reader closed standard output, as `head` does once it has read enough. It ends a run cleanly.
    case brokenPipe
    /// Writing to a file descriptor failed with `errno` `code`.
    case writeFailed(code: Int32)
    /// Writing the file at `path` failed.
    case fileWriteFailed(path: String, reason: String)

    var description: String {
        switch self {
        case .brokenPipe:
            "Standard output was closed."
        case let .writeFailed(code):
            "Could not write output: \(String(cString: strerror(code)))."
        case let .fileWriteFailed(path, reason):
            "Could not write \(path): \(reason)"
        }
    }
}

/// Writes rendered outputs: every file first, each replaced atomically, then standard output, so a reader that
/// closes standard output early cannot stop a file from being written.
struct OutputWriter {
    let context: CommandContext

    func write(_ outputs: [RenderedOutput]) throws {
        for output in outputs {
            guard case let .file(path) = output.destination else { continue }
            do {
                try Data(output.text.utf8).write(to: context.fileURL(path), options: .atomic)
            } catch {
                throw OutputWriterError.fileWriteFailed(path: path, reason: error.localizedDescription)
            }
        }
        for output in outputs where output.destination == .standardOutput {
            try context.standardOutput.write(output.text)
        }
    }
}

/// Writes whole buffers to file descriptors.
enum FileDescriptorWriter {
    /// Writes every byte of `data`, retrying partial and interrupted writes. `SIGPIPE` is ignored while it writes,
    /// so a closed reader ends the write with ``OutputWriterError/brokenPipe`` instead of stopping the process.
    static func write(_ data: Data, to descriptor: Int32) throws {
        let previous = signal(SIGPIPE, SIG_IGN)
        defer { signal(SIGPIPE, previous) }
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
                if code == EINTR || code == EAGAIN {
                    continue
                }
                throw code == EPIPE ? OutputWriterError.brokenPipe : OutputWriterError.writeFailed(code: code)
            }
        }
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
