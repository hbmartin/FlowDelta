import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

// swift6-safety-justification: the pipe drain calls consume on its serial queue, and finish runs only after the
// drain has finished.
/// Reads the whole comparison's `git diff` output as it arrives and keeps only the patches that name one of its
/// paths, so that the output is never held whole: it holds the patches it keeps, the headers of the patch it is
/// reading and the first bytes of the line it is reading, and drops every other patch as it reads it.
///
/// A patch starts at a line that starts with `diff --git `, and its headers run up to its first hunk, a line that
/// starts with `@@`, or up to the next patch when it has none. Once its headers are read, the paths they name, as
/// `GitPatchSection` reads them, byte for byte, decide whether the patch is kept. Text before the first patch is
/// dropped. `finish()` returns the patches kept, from which each file keeps its own as `GitWholeDiff` finds it.
final class GitWholeDiffCollector: @unchecked Sendable {
    /// What the collector does with the bytes it reads.
    private enum State {
        /// Drops them: text before the first patch, or a patch that names none of the paths.
        case dropping
        /// Holds them as the headers of the current patch, until they are read.
        case readingHeaders
        /// Keeps them, as part of a patch that names one of the paths.
        case keeping
    }

    private static let patchStart = Array("diff --git ".utf8)
    private static let hunkStart = Array("@@".utf8)

    private let paths: Set<[UInt8]>
    private var state = State.dropping
    private var kept = Data()
    private var headers = Data()
    /// The first bytes of the line being read, while they cannot yet tell whether it starts a patch or a hunk.
    private var lineStart: [UInt8] = []
    /// Whether the line being read has been told apart, so that the rest of its bytes go where the state says.
    private var lineIsSorted = false

    /// A collector of the patches that name one of `paths` on either side.
    init(paths: some Sequence<String>) {
        self.paths = Set(paths.map { Array($0.utf8) })
    }

    /// The bytes the collector holds: the patches kept, the headers being read and the start of a line.
    var retainedByteCount: Int {
        kept.count + headers.count + lineStart.count
    }

    /// Reads the next chunk of output, which can end anywhere in a line.
    func consume(_ chunk: Data) {
        chunk.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let newline = memchr(base + offset, Int32(UInt8(ascii: "\n")), buffer.count - offset)
                let end = newline.map { base.distance(to: UnsafeRawPointer($0)) + 1 } ?? buffer.count
                read(UnsafeRawBufferPointer(rebasing: buffer[offset ..< end]), endsLine: newline != nil)
                offset = end
            }
        }
    }

    /// The patches kept, once the output has ended.
    func finish() -> GitWholeDiff {
        if !lineIsSorted, !lineStart.isEmpty {
            sortLine()
        }
        endPatch()
        return GitWholeDiff(kept)
    }

    /// Reads the next bytes of a line, the last of it when `endsLine`.
    private func read(_ bytes: UnsafeRawBufferPointer, endsLine: Bool) {
        var rest = bytes[...]
        if !lineIsSorted {
            let needed = Self.patchStart.count - lineStart.count
            lineStart += rest.prefix(needed)
            rest = rest.dropFirst(needed)
            guard lineStart.count == Self.patchStart.count || endsLine else { return }
            sortLine()
        }
        append(UnsafeRawBufferPointer(rebasing: rest))
        if endsLine {
            lineIsSorted = false
            lineStart.removeAll(keepingCapacity: true)
        }
    }

    /// Tells from the first bytes of the line being read whether it starts a patch, or the first hunk of the
    /// patch whose headers are being read, and sends them where the state then says.
    private func sortLine() {
        lineIsSorted = true
        if lineStart.starts(with: Self.patchStart) {
            endPatch()
            state = .readingHeaders
        } else if state == .readingHeaders, lineStart.starts(with: Self.hunkStart) {
            endHeaders()
        }
        lineStart.withUnsafeBytes(append)
    }

    /// Ends the patch being read, deciding whether to keep it if its headers are still being read.
    private func endPatch() {
        if state == .readingHeaders {
            endHeaders()
        }
        state = .dropping
    }

    /// Keeps the headers read, and the rest of their patch, when they name one of the paths.
    private func endHeaders() {
        let named = GitPatchSection.sections(of: headers).flatMap(\.namedPaths)
        if named.contains(where: paths.contains) {
            kept.append(headers)
            state = .keeping
        } else {
            state = .dropping
        }
        headers.removeAll(keepingCapacity: true)
    }

    /// Sends `bytes` where the state says.
    private func append(_ bytes: UnsafeRawBufferPointer) {
        guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), !bytes.isEmpty else { return }
        switch state {
        case .dropping:
            break
        case .readingHeaders:
            headers.append(base, count: bytes.count)
        case .keeping:
            kept.append(base, count: bytes.count)
        }
    }
}
