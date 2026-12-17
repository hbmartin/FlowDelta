import FlowDeltaCore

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
    /// `new file` and `deleted file` modes and its `diff --git` line name them instead.
    ///
    /// Output with one patch or none is returned as it is, and so is output in which no patch is the file's, as when
    /// its headers spell the paths otherwise.
    static func patch(in output: String, path: String, oldPath: String? = nil) -> String {
        let sections = GitPatchSection.sections(of: output)
        let kept = sections.filter { $0.belongs(oldPath: oldPath ?? path, newPath: path) }
        guard !kept.isEmpty, kept.count < sections.count else { return output }
        return kept.map { String($0.text) }.joined()
    }
}

/// One file's patch in `git diff` output: the text from its `diff --git` line up to the next one, and the paths its
/// headers name.
struct GitPatchSection {
    /// A path a patch header names on one side.
    enum HeaderPath: Equatable {
        /// The headers do not say.
        case unknown
        /// The file is missing on this side: `/dev/null`, or a new or deleted file's mode.
        case missing
        case path(String)
    }

    let text: Substring
    private(set) var oldPath = HeaderPath.unknown
    private(set) var newPath = HeaderPath.unknown

    /// Whether the patch can be the one of a file at `oldPath` before the change and `newPath` after it: neither of
    /// its paths names another file, by its bytes.
    func belongs(oldPath: String, newPath: String) -> Bool {
        if case let .path(path) = self.oldPath, !GitPath.isSame(path, as: oldPath) {
            return false
        }
        if case let .path(path) = self.newPath, !GitPath.isSame(path, as: newPath) {
            return false
        }
        return true
    }

    /// The patches of `output`, in order. Text before the first `diff --git` line, if any, is a section of its own
    /// whose paths are unknown.
    static func sections(of output: String) -> [GitPatchSection] {
        let bytes = output.utf8
        var starts: [String.Index] = []
        var lineStart = bytes.startIndex
        while lineStart < bytes.endIndex {
            if bytes[lineStart...].starts(with: "diff --git ".utf8) {
                starts.append(lineStart)
            }
            guard let newline = bytes[lineStart...].firstIndex(of: UInt8(ascii: "\n")) else { break }
            lineStart = bytes.index(after: newline)
        }
        if starts.first != output.startIndex {
            starts.insert(output.startIndex, at: 0)
        }
        return starts.indices.map { index in
            let end = index + 1 < starts.count ? starts[index + 1] : output.endIndex
            return GitPatchSection(text: output[starts[index] ..< end])
        }
    }

    private init(text: Substring) {
        self.text = text
        var gitLine: Substring?
        var isNew = false
        var isDeleted = false
        for line in text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            var line = Substring(line)
            if line.hasSuffix("\r") {
                line = line.dropLast()
            }
            if line.hasPrefix("@@") {
                break
            } else if let rest = line.droppingPrefixBytes("diff --git ") {
                gitLine = rest
            } else if let rest = line.droppingPrefixBytes("--- ") {
                oldPath = Self.filePath(rest, prefix: "a/")
            } else if let rest = line.droppingPrefixBytes("+++ ") {
                newPath = Self.filePath(rest, prefix: "b/")
            } else if let rest = line.droppingPrefixBytes("rename from ") ?? line.droppingPrefixBytes("copy from ") {
                oldPath = .path(UnifiedDiffParser.headerPath(rest))
            } else if let rest = line.droppingPrefixBytes("rename to ") ?? line.droppingPrefixBytes("copy to ") {
                newPath = .path(UnifiedDiffParser.headerPath(rest))
            } else if line.hasPrefix("new file mode ") {
                isNew = true
            } else if line.hasPrefix("deleted file mode ") {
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

    /// A `---` or `+++` path: missing for `/dev/null`, and otherwise without the side's prefix.
    private static func filePath(_ field: Substring, prefix: String) -> HeaderPath {
        let path = UnifiedDiffParser.headerPath(field)
        guard path != "/dev/null" else { return .missing }
        return .path(UnifiedDiffParser.path(path, droppingPrefix: prefix) ?? path)
    }

    /// The paths of a `diff --git a/<old> b/<new>` line, less their prefixes: each quoted path as git quotes it, or,
    /// for paths that are not quoted, one path written twice, since a space could end either. Nil otherwise.
    private static func gitLinePaths(_ rest: Substring) -> (old: String, new: String)? {
        let old: String
        let new: String
        if rest.hasPrefix("\""), let end = closingQuote(in: rest) {
            let remainder = rest[rest.utf8.index(after: end)...]
            guard remainder.hasPrefix(" ") else { return nil }
            old = UnifiedDiffParser.headerPath(rest[...end])
            new = UnifiedDiffParser.headerPath(remainder.dropFirst())
        } else {
            let bytes = Array(rest.utf8)
            guard bytes.count >= 5, (bytes.count - 5).isMultiple(of: 2) else { return nil }
            let space = (bytes.count - 5) / 2 + 2
            guard bytes[space] == UInt8(ascii: " "),
                  let first = String(validating: bytes[..<space], as: UTF8.self),
                  let second = String(validating: bytes[(space + 1)...], as: UTF8.self)
            else { return nil }
            old = first
            new = second
        }
        guard let oldPath = UnifiedDiffParser.path(old, droppingPrefix: "a/"),
              let newPath = UnifiedDiffParser.path(new, droppingPrefix: "b/")
        else { return nil }
        return rest.hasPrefix("\"") || GitPath.isSame(oldPath, as: newPath) ? (oldPath, newPath) : nil
    }

    /// The index of the double quote that closes the quoted string `text` starts with.
    private static func closingQuote(in text: Substring) -> Substring.Index? {
        let bytes = text.utf8
        var index = bytes.index(after: bytes.startIndex)
        while index < bytes.endIndex {
            switch bytes[index] {
            case UInt8(ascii: "\\"):
                index = bytes.index(after: index)
                guard index < bytes.endIndex else { return nil }
            case UInt8(ascii: "\""):
                return index
            default:
                break
            }
            index = bytes.index(after: index)
        }
        return nil
    }
}
