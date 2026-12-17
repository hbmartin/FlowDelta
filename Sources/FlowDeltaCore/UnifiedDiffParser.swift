import Foundation

public enum UnifiedDiffParserError: Error, Equatable {
    case malformedHunkHeader(String)
}

/// Reads `git diff` output. Lines end at each LF byte, so a patch of CRLF source keeps its hunks apart: in Swift,
/// `"\r\n"` is one `Character`, and splitting on the `Character` `"\n"` would join a CRLF line to the next. Header
/// and path lines are read without a trailing CR; hunk body lines keep theirs, as the source has it. A hunk header's
/// heading, the source line git copies after its spans, is kept as written, form feeds and other separators included.
///
/// A `---` or `+++` path is read as git writes it: up to the tab git adds after a path that holds a space,
/// unquoted when git writes it in C-style double quotes, as it does for a path that holds a double quote, a
/// backslash, a control character or, unless `core.quotePath` is off, a byte outside ASCII, and without an `a/` or
/// `b/` prefix. `/dev/null` reads as no path.
public struct UnifiedDiffParser: Sendable {
    public init() {}

    public func parse(_ value: String) throws -> [UnifiedFilePatch] {
        let lines = value.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            .map { String(Substring($0)) }
        var patches: [UnifiedFilePatch] = []
        var oldPath: String?
        var newPath: String?
        var hunks: [UnifiedDiffHunk] = []
        var index = 0

        func finishPatch() {
            if oldPath != nil || newPath != nil || !hunks.isEmpty {
                patches.append(UnifiedFilePatch(oldPath: oldPath, newPath: newPath, hunks: hunks))
            }
            oldPath = nil
            newPath = nil
            hunks = []
        }

        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("diff --git ") {
                finishPatch()
            } else if let field = line[...].droppingPrefixBytes("--- ") {
                oldPath = normalizedPath(Self.droppingCarriageReturn(field))
            } else if let field = line[...].droppingPrefixBytes("+++ ") {
                newPath = normalizedPath(Self.droppingCarriageReturn(field))
            } else if line.hasPrefix("@@") {
                let header = try parseHunkHeader(Self.droppingCarriageReturn(line[...]))
                var body: [String] = []
                index += 1
                while index < lines.count,
                      !lines[index].hasPrefix("@@"),
                      !lines[index].hasPrefix("diff --git ")
                {
                    body.append(lines[index])
                    index += 1
                }
                hunks.append(UnifiedDiffHunk(
                    oldLines: header.old,
                    newLines: header.new,
                    context: header.context,
                    lines: body
                ))
                continue
            }
            index += 1
        }
        finishPatch()
        return patches
    }

    /// `line` without the CR of a CRLF ending.
    private static func droppingCarriageReturn(_ line: Substring) -> String {
        String(line.hasSuffix("\r") ? line.dropLast() : line)
    }

    private func normalizedPath(_ value: String) -> String? {
        let path = Self.headerPath(value[...])
        if path == "/dev/null" {
            return nil
        }
        return Self.path(path, droppingPrefix: "a/") ?? Self.path(path, droppingPrefix: "b/") ?? path
    }

    /// `path` without the side prefix `prefix`, such as `a/`, or nil when it does not start with it. The bytes are
    /// compared rather than the `Character`s, since a file name that starts with a combining mark joins the mark to
    /// the prefix's `/`.
    package static func path(_ path: String, droppingPrefix prefix: String) -> String? {
        path[...].droppingPrefixBytes(prefix).map(String.init)
    }

    /// A path field of a patch header as git writes it, with its side's prefix: up to a tab, and unquoted when it is
    /// in C-style double quotes. A quoted field that does not close, or holds an escape git does not write, is read
    /// as written.
    package static func headerPath(_ field: Substring) -> String {
        let field = field.firstIndex(of: "\t").map { field[..<$0] } ?? field
        guard field.hasPrefix("\""), let unquoted = unquoted(field.utf8) else { return String(field) }
        return unquoted
    }

    /// The text of a C-style quoted string as git writes one, as `unquotedBytes(_:)` reads it, or nil when it is not
    /// one or its bytes are not UTF-8.
    package static func unquoted(_ quoted: Substring.UTF8View) -> String? {
        unquotedBytes(quoted).flatMap { String(validating: $0, as: UTF8.self) }
    }

    /// The bytes of a C-style quoted string as git writes one, with `\a`, `\b`, `\t`, `\n`, `\v`, `\f`, `\r`, `\"`,
    /// `\\` and three octal digits for a byte, whether or not they are UTF-8, or nil when it is not one. Text after
    /// the closing quote is ignored.
    package static func unquotedBytes(_ quoted: some Collection<UInt8>) -> [UInt8]? {
        var bytes: [UInt8] = []
        guard !quoted.isEmpty else { return nil }
        var index = quoted.index(after: quoted.startIndex)
        while index < quoted.endIndex {
            let byte = quoted[index]
            index = quoted.index(after: index)
            switch byte {
            case UInt8(ascii: "\""):
                return bytes
            case UInt8(ascii: "\\"):
                guard index < quoted.endIndex else { return nil }
                let escape = quoted[index]
                index = quoted.index(after: index)
                if let value = escapes[escape] {
                    bytes.append(value)
                } else if (UInt8(ascii: "0") ... UInt8(ascii: "3")).contains(escape) {
                    var value = escape - UInt8(ascii: "0")
                    for _ in 0 ..< 2 {
                        guard index < quoted.endIndex, (UInt8(ascii: "0") ... UInt8(ascii: "7")).contains(quoted[index])
                        else { return nil }
                        // The digit is a number before it is added: its ASCII code would overflow a byte from \320.
                        value = value * 8 + (quoted[index] - UInt8(ascii: "0"))
                        index = quoted.index(after: index)
                    }
                    bytes.append(value)
                } else {
                    return nil
                }
            default:
                bytes.append(byte)
            }
        }
        return nil
    }

    /// The byte each one-letter escape of a C-style quoted path stands for.
    private static let escapes: [UInt8: UInt8] = [
        UInt8(ascii: "a"): 0x07, UInt8(ascii: "b"): 0x08, UInt8(ascii: "t"): 0x09, UInt8(ascii: "n"): 0x0A,
        UInt8(ascii: "v"): 0x0B, UInt8(ascii: "f"): 0x0C, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "\""): 0x22,
        UInt8(ascii: "\\"): 0x5C
    ]

    /// The spans of a hunk header and its heading: the text after the second `@@` and one space, as git copied it
    /// from the source. Only the spans are matched, since the heading can hold a form feed, a vertical tab, U+0085,
    /// U+2028 or U+2029, which `.` and `$` would read as the end of a line.
    private func parseHunkHeader(
        _ line: String
    ) throws -> (old: DiffLineSpan, new: DiffLineSpan, context: String) {
        let expression = try NSRegularExpression(pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@ ?"#)
        let range = NSRange(location: 0, length: line.utf16.count)
        guard let match = expression.firstMatch(in: line, range: range), match.range.location != NSNotFound else {
            throw UnifiedDiffParserError.malformedHunkHeader(line)
        }
        func text(_ group: Int) -> String? {
            let range = match.range(at: group)
            guard range.location != NSNotFound else { return nil }
            return line.utf16Substring(range.location ..< range.location + range.length)
        }
        func integer(_ group: Int, default defaultValue: Int? = nil) -> Int? {
            guard let digits = text(group) else { return defaultValue }
            return Int(digits)
        }
        guard let oldStart = integer(1),
              let oldCount = integer(2, default: 1),
              let newStart = integer(3),
              let newCount = integer(4, default: 1)
        else {
            throw UnifiedDiffParserError.malformedHunkHeader(line)
        }
        let context = line.utf16Substring(NSMaxRange(match.range) ..< line.utf16.count)
        return (
            DiffLineSpan(start: oldStart, count: oldCount),
            DiffLineSpan(start: newStart, count: newCount),
            context
        )
    }
}

public extension UnifiedFilePatch {
    /// Whether the patch names the file at `oldPath` before the change or at `newPath` after it: its `---` path is
    /// `oldPath`, or its `+++` path is `newPath`, byte for byte, as git tells files apart. A nil path names no file on
    /// its side.
    func names(oldPath: String?, newPath: String?) -> Bool {
        func isSame(_ named: String?, _ path: String?) -> Bool {
            guard let named, let path else { return false }
            return ExactPath.isSame(named, as: path)
        }
        return isSame(self.oldPath, oldPath) || isSame(self.newPath, newPath)
    }

    /// The hunks of the file at `oldPath` before the change and `newPath` after it, from `patches`: those of the
    /// patches that name it, as `names(oldPath:newPath:)` reads them, or every hunk when none does, as for hunks
    /// without file headers. Git's diff for one path also holds the patches of the files under a directory of that
    /// name, as when a file and a directory trade places, and this leaves theirs out.
    static func hunks(in patches: [UnifiedFilePatch], oldPath: String?, newPath: String?) -> [UnifiedDiffHunk] {
        let named = patches.filter { $0.names(oldPath: oldPath, newPath: newPath) }
        return (named.isEmpty ? patches : named).flatMap(\.hunks)
    }
}

package extension Substring {
    /// The text after `prefix` when the text's UTF-8 bytes start with the prefix's, or nil. Unlike `hasPrefix(_:)`,
    /// which compares `Character`s, this finds a prefix that a combining mark follows, as in `a/` before `\u{301}x`.
    func droppingPrefixBytes(_ prefix: String) -> Substring? {
        guard utf8.starts(with: prefix.utf8) else { return nil }
        return self[utf8.index(utf8.startIndex, offsetBy: prefix.utf8.count)...]
    }
}
