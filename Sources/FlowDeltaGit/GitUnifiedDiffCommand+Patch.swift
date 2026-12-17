import FlowDeltaCore
import Foundation

public extension GitUnifiedDiffCommand {
    /// The patch of one file in `output`, which git printed for `arguments(base:target:path:oldPath:)` with the same
    /// `path` and `oldPath`, or for `renameArguments(base:target:oldPath:newPath:changedPaths:)` with `path` as the
    /// new path.
    ///
    /// A path also names the files under a directory of that name, so when a file and a directory trade places, as
    /// when `Value.swift` becomes a directory holding `Value.swift/Child.swift`, git prints the patches of both, and
    /// the whole comparison's diff that `renameArguments` can give holds every changed file's patch. This
    /// keeps the file's own: the patches whose old path is the file's path in `base` (`oldPath`, or `path` when it is
    /// nil) or none, and whose new path is `path` or none. A patch's paths are its `---` and `+++` paths, read as
    /// `UnifiedDiffParser` reads them; a patch without hunks has none, so its `rename` and `copy` lines, its
    /// `new file` and `deleted file` modes and its `diff --git` line name them instead. Paths are compared by their
    /// bytes, as git compares them.
    ///
    /// Output with one patch or none is returned as it is, and so is output in which no patch is the file's, as when
    /// its headers spell the paths otherwise.
    static func patch(in output: String, path: String, oldPath: String? = nil) -> String {
        let bytes = Data(output.utf8)
        let kept = patch(in: bytes, path: path, oldPath: oldPath)
        // Patches start at the start of a line, so the bytes kept of UTF-8 text are UTF-8 too.
        return kept.count == bytes.count ? output : String(bytes: kept, encoding: .utf8) ?? output
    }

    /// `patch(in:path:oldPath:)` for output as git wrote it, before it is decoded. The whole comparison's diff holds
    /// every changed file's patch, and another file's can hold text that is not UTF-8, such as a file in Latin-1, so
    /// keep the file's own patch first, and then decode it alone.
    static func patch(in output: Data, path: String, oldPath: String? = nil) -> Data {
        let sections = GitPatchSection.sections(of: output)
        let kept = sections.filter { $0.belongs(oldPath: oldPath ?? path, newPath: path) }
        guard !kept.isEmpty, kept.count < sections.count else { return output }
        return kept.reduce(into: Data()) { $0.append(output[$1.range]) }
    }
}

/// One file's patch in `git diff` output: the bytes from its `diff --git` line up to the next one, and the paths its
/// headers name, byte for byte, whether or not they are UTF-8.
struct GitPatchSection {
    /// A path a patch header names on one side.
    enum HeaderPath: Equatable {
        /// The headers do not say.
        case unknown
        /// The file is missing on this side: `/dev/null`, or a new or deleted file's mode.
        case missing
        case path([UInt8])
    }

    /// Where the patch lies in the output.
    let range: Range<Data.Index>
    private(set) var oldPath = HeaderPath.unknown
    private(set) var newPath = HeaderPath.unknown

    /// The paths the headers name, each once.
    var namedPaths: [[UInt8]] {
        var paths: [[UInt8]] = []
        for case let .path(path) in [oldPath, newPath] where !paths.contains(path) {
            paths.append(path)
        }
        return paths
    }

    /// Whether the patch can be the one of a file at `oldPath` before the change and `newPath` after it: neither of
    /// its paths names another file, by its bytes.
    func belongs(oldPath: String, newPath: String) -> Bool {
        if case let .path(path) = self.oldPath, !path.elementsEqual(oldPath.utf8) {
            return false
        }
        if case let .path(path) = self.newPath, !path.elementsEqual(newPath.utf8) {
            return false
        }
        return true
    }

    /// Whether `output`, a diff by pathspecs of a file at `oldPath` before the change and at `path` after it, as
    /// `GitUnifiedDiffCommand.patch(in:path:oldPath:)` takes them, pairs the file's paths as the change does: some
    /// patch names one of them, every patch that does belongs to the file, and when the two paths differ, one names
    /// both. A diff whose pathspecs select another changed path can pair the file with it instead, or leave it added
    /// or deleted.
    static func pairs(_ output: Data, path: String, oldPath: String? = nil) -> Bool {
        let (old, new) = (Array((oldPath ?? path).utf8), Array(path.utf8))
        let named = sections(of: output).filter { section in
            section.namedPaths.contains { $0 == old || $0 == new }
        }
        guard !named.isEmpty, named.allSatisfy({ $0.belongs(oldPath: oldPath ?? path, newPath: path) }) else {
            return false
        }
        return old == new || named.contains { $0.oldPath == .path(old) && $0.newPath == .path(new) }
    }

    /// The patches of `output`, in order. Text before the first `diff --git` line, if any, is a section of its own
    /// whose paths are unknown.
    static func sections(of output: Data) -> [GitPatchSection] {
        let offsets = output.withUnsafeBytes { buffer in
            var starts: [Int] = []
            var lineStart = 0
            while lineStart < buffer.count {
                if buffer[lineStart...].starts(with: "diff --git ".utf8) {
                    starts.append(lineStart)
                }
                guard let newline = buffer[lineStart...].firstIndex(of: UInt8(ascii: "\n")) else { break }
                lineStart = newline + 1
            }
            return starts
        }
        var starts = offsets.map { output.startIndex + $0 }
        if starts.first != output.startIndex {
            starts.insert(output.startIndex, at: 0)
        }
        return starts.indices.map { index in
            let end = index + 1 < starts.count ? starts[index + 1] : output.endIndex
            return GitPatchSection(output: output, range: starts[index] ..< end)
        }
    }

    /// Reads the header lines of the patch at `range` of `output`, up to its first hunk.
    private init(output: Data, range: Range<Data.Index>) {
        self.range = range
        var gitLine: ArraySlice<UInt8>?
        var isNew = false
        var isDeleted = false
        var lineStart = range.lowerBound
        while lineStart < range.upperBound {
            let lineEnd = output[lineStart ..< range.upperBound].firstIndex(of: UInt8(ascii: "\n")) ?? range.upperBound
            var line = ArraySlice(output[lineStart ..< lineEnd])
            lineStart = lineEnd + 1
            if line.last == UInt8(ascii: "\r") {
                line = line.dropLast()
            }
            if line.starts(with: "@@".utf8) {
                break
            } else if let rest = Self.rest(of: line, after: "diff --git ") {
                gitLine = rest
            } else if let rest = Self.rest(of: line, after: "--- ") {
                oldPath = Self.filePath(rest, prefix: "a/")
            } else if let rest = Self.rest(of: line, after: "+++ ") {
                newPath = Self.filePath(rest, prefix: "b/")
            } else if let rest = Self.rest(of: line, after: "rename from ", "copy from ") {
                oldPath = .path(Self.headerPath(rest))
            } else if let rest = Self.rest(of: line, after: "rename to ", "copy to ") {
                newPath = .path(Self.headerPath(rest))
            } else if line.starts(with: "new file mode ".utf8) {
                isNew = true
            } else if line.starts(with: "deleted file mode ".utf8) {
                isDeleted = true
            }
        }
        let named = gitLine.flatMap(Self.gitLinePaths)
        if oldPath == .unknown {
            oldPath = isNew ? .missing : named.map { .path($0.old) } ?? .unknown
        }
        if newPath == .unknown {
            newPath = isDeleted ? .missing : named.map { .path($0.new) } ?? .unknown
        }
    }

    /// The bytes of `line` after the first of `prefixes` it starts with, or nil when it starts with none.
    private static func rest(of line: ArraySlice<UInt8>, after prefixes: String...) -> ArraySlice<UInt8>? {
        prefixes.first { line.starts(with: $0.utf8) }.map { line.dropFirst($0.utf8.count) }
    }

    /// A path field of a patch header, as `UnifiedDiffParser.headerPath(_:)` reads one: up to a tab, and unquoted
    /// when it is in C-style double quotes, here into bytes that need not be UTF-8.
    private static func headerPath(_ field: ArraySlice<UInt8>) -> [UInt8] {
        let field = field.firstIndex(of: UInt8(ascii: "\t")).map { field[..<$0] } ?? field
        guard field.first == UInt8(ascii: "\""), let unquoted = UnifiedDiffParser.unquotedBytes(field) else {
            return Array(field)
        }
        return unquoted
    }

    /// A `---` or `+++` path: missing for `/dev/null`, and otherwise without the side's prefix.
    private static func filePath(_ field: ArraySlice<UInt8>, prefix: String) -> HeaderPath {
        let path = headerPath(field)
        guard !path.elementsEqual("/dev/null".utf8) else { return .missing }
        return .path(path.starts(with: prefix.utf8) ? Array(path.dropFirst(prefix.utf8.count)) : path)
    }

    /// The paths of a `diff --git a/<old> b/<new>` line, less their prefixes: each quoted path as git quotes it, or,
    /// for paths that are not quoted, one path written twice, since a space could end either. Nil otherwise.
    private static func gitLinePaths(_ rest: ArraySlice<UInt8>) -> (old: [UInt8], new: [UInt8])? {
        let quote = UInt8(ascii: "\"")
        let old: [UInt8]
        let new: [UInt8]
        if rest.first == quote, let end = closingQuote(in: rest) {
            let remainder = rest[(end + 1)...]
            guard remainder.first == UInt8(ascii: " ") else { return nil }
            old = headerPath(rest[...end])
            new = headerPath(remainder.dropFirst())
        } else {
            let bytes = Array(rest)
            guard bytes.count >= 5, (bytes.count - 5).isMultiple(of: 2) else { return nil }
            let space = (bytes.count - 5) / 2 + 2
            guard bytes[space] == UInt8(ascii: " ") else { return nil }
            old = Array(bytes[..<space])
            new = Array(bytes[(space + 1)...])
        }
        guard old.starts(with: "a/".utf8), new.starts(with: "b/".utf8) else { return nil }
        let (oldPath, newPath) = (Array(old.dropFirst(2)), Array(new.dropFirst(2)))
        return rest.first == quote || oldPath == newPath ? (oldPath, newPath) : nil
    }

    /// The index of the double quote that closes the quoted string `text` starts with.
    private static func closingQuote(in text: ArraySlice<UInt8>) -> Int? {
        var index = text.startIndex + 1
        while index < text.endIndex {
            switch text[index] {
            case UInt8(ascii: "\\"):
                index += 1
                guard index < text.endIndex else { return nil }
            case UInt8(ascii: "\""):
                return index
            default:
                break
            }
            index += 1
        }
        return nil
    }
}

/// The whole comparison's `git diff` output, which `GitComparisonPlan` runs once for the files it cannot diff by
/// their own paths, and from which each of them keeps its patch. The plan holds only the patches that name one of
/// those files, which a `GitWholeDiffCollector` keeps as the output arrives.
///
/// The patches are found in the output's bytes, so another file's patch can hold text that is not UTF-8. Each patch is
/// found by the paths its headers name, as `GitUnifiedDiffCommand.patch(in:path:oldPath:)` reads them.
struct GitWholeDiff {
    private let output: Data
    private let sections: [GitPatchSection]
    /// The indices of the sections that name each path, in order.
    private let sectionsByPath: [[UInt8]: [Int]]

    init(_ output: Data) {
        self.output = output
        sections = GitPatchSection.sections(of: output)
        var sectionsByPath: [[UInt8]: [Int]] = [:]
        for (index, section) in sections.enumerated() {
            for path in section.namedPaths {
                sectionsByPath[path, default: []].append(index)
            }
        }
        self.sectionsByPath = sectionsByPath
    }

    /// The patches of the file at `path`, at `oldPath` before the change when that differs: those that name one of
    /// its paths and no other file's, in order. A file git printed no patch for, as when its contents did not change,
    /// has none, and an empty diff.
    func patch(path: String, oldPath: String?) -> Data {
        let oldPath = oldPath ?? path
        let candidates = Set([path, oldPath].flatMap { sectionsByPath[Array($0.utf8)] ?? [] })
        return candidates.sorted().filter { sections[$0].belongs(oldPath: oldPath, newPath: path) }
            .reduce(into: Data()) { $0.append(output[sections[$1].range]) }
    }
}
