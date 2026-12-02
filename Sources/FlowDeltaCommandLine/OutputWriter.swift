@preconcurrency import ArgumentParser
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
    /// The reader closed standard output or a FIFO, as `head` does once it has read enough. It ends a run cleanly.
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
            "Could not write output: \(FileSystem.message(for: code))."
        case let .fileWriteFailed(path, reason):
            "Could not write \(path): \(reason)"
        }
    }
}

/// Writes a run's rendered outputs.
///
/// It resolves every file destination when it is made, before any analysis, and rejects two that name one file. It
/// then writes in three steps, so a failure leaves earlier files as they were:
///
/// 1. Each missing or regular file is written to a temporary file beside it, and only once all of them are written
///    are they renamed over their targets.
/// 2. Devices and FIFOs, which cannot be replaced, are written in place.
/// 3. Standard output is written last, so a reader that closes it early cannot stop a file from being written.
struct OutputWriter {
    let context: CommandContext
    private let targets: [String: OutputTarget]

    /// Resolves `destinations`, throwing `ValidationError` when two of them name the same file.
    init(context: CommandContext, destinations: [OutputDestination]) throws {
        var targets: [String: OutputTarget] = [:]
        var owners: [String: String] = [:]
        for case let .file(path) in destinations {
            let target = try OutputTarget(path: path, url: context.fileURL(path))
            if let earlier = owners[target.identity] {
                throw ValidationError(
                    earlier == path ? "Two outputs write to \(path)." : "\(earlier) and \(path) are the same file."
                )
            }
            owners[target.identity] = path
            targets[path] = target
        }
        self.context = context
        self.targets = targets
    }

    func write(_ outputs: [RenderedOutput]) throws {
        var replacements: [(data: Data, path: String, file: URL)] = []
        var inPlace: [(data: Data, path: String, file: URL)] = []
        for output in outputs {
            guard case let .file(path) = output.destination else { continue }
            let target = try targets[path] ?? OutputTarget(path: path, url: context.fileURL(path))
            switch target.mode {
            case let .replace(file):
                replacements.append((Data(output.text.utf8), path, file))
            case let .inPlace(file):
                inPlace.append((Data(output.text.utf8), path, file))
            }
        }
        var staged: [StagedFile] = []
        do {
            for replacement in replacements {
                try staged.append(StagedFile(replacement.data, replacing: replacement.file, path: replacement.path))
            }
            while let next = staged.first {
                try next.commit()
                staged.removeFirst()
            }
        } catch {
            staged.forEach { $0.discard() }
            throw error
        }
        for output in inPlace {
            try Self.writeInPlace(output.data, to: output.file, path: output.path)
        }
        for output in outputs where output.destination == .standardOutput {
            try context.standardOutput.write(output.text)
        }
    }

    /// Opens an existing file such as a device or FIFO and writes `data` to it.
    private static func writeInPlace(_ data: Data, to file: URL, path: String) throws {
        let descriptor = open(file.path, O_WRONLY)
        guard descriptor >= 0 else {
            throw OutputWriterError.fileWriteFailed(path: path, reason: FileSystem.message(for: errno))
        }
        defer { close(descriptor) }
        do {
            try FileDescriptorWriter.write(data, to: descriptor)
        } catch let OutputWriterError.writeFailed(code) {
            throw OutputWriterError.fileWriteFailed(path: path, reason: FileSystem.message(for: code))
        }
    }
}

/// A file's new contents, written in full to a temporary file beside it and not yet renamed over it.
private struct StagedFile {
    let path: String
    let temporary: URL
    let destination: URL

    init(_ data: Data, replacing destination: URL, path: String) throws {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).flowdelta")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o666)
        guard descriptor >= 0 else {
            throw OutputWriterError.fileWriteFailed(path: path, reason: FileSystem.message(for: errno))
        }
        var failure: (any Error)?
        do {
            try FileDescriptorWriter.write(data, to: descriptor)
        } catch {
            failure = error
        }
        if close(descriptor) != 0, failure == nil {
            failure = OutputWriterError.writeFailed(code: errno)
        }
        if let failure {
            unlink(temporary.path)
            guard case let OutputWriterError.writeFailed(code)? = failure as? OutputWriterError else { throw failure }
            throw OutputWriterError.fileWriteFailed(path: path, reason: FileSystem.message(for: code))
        }
        self.path = path
        self.temporary = temporary
        self.destination = destination
    }

    /// Renames the temporary file over the destination.
    func commit() throws {
        guard rename(temporary.path, destination.path) == 0 else {
            throw OutputWriterError.fileWriteFailed(path: path, reason: FileSystem.message(for: errno))
        }
    }

    /// Removes the temporary file.
    func discard() {
        unlink(temporary.path)
    }
}

extension FileSystem {
    /// The C library's message for `errno` `code`.
    static func message(for code: Int32) -> String {
        String(cString: strerror(code))
    }
}
