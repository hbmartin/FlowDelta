import Foundation

public extension SyntaxNode {
    /// Kinds whose uncovered text is literal content, so its whitespace counts: Python's string contents and
    /// format specifiers, and Swift's escaped characters and raw strings.
    static let literalContentKinds: Set<String> = [
        "string_content", "format_specifier", "str_escaped_char", "raw_string_literal"
    ]

    /// The source text of an inner node that none of its children covers, as the structural digests read it, or
    /// nil when there is none. A grammar leaves text out of every child when it hides the token that holds it,
    /// such as the plain characters of a Python string between two escapes, the digits of a Swift `\u{…}`, or
    /// Swift's `throws` before a thrown type.
    ///
    /// Each gap, before the first child, between two children or after the last, is read the way leaves are. In
    /// `literalContentKinds` it is kept as written, like a named leaf. Elsewhere it is code, where whitespace and
    /// line continuations only separate words: runs of them become one space and the ends are trimmed. Gaps left
    /// empty are dropped, so a node whose children cover all but whitespace has no label and keeps the digest it
    /// had before uncovered text was read. Each kept gap is written as `{position:length:text}`, with the number of
    /// children before it and its UTF-16 length, so the label is unambiguous.
    var uncoveredTextLabel: String? {
        guard !children.isEmpty else { return nil }
        let start = range.start.utf16Offset
        let length = range.end.utf16Offset - start
        var label = ""
        var cursor = 0
        for position in 0 ... children.count {
            let end = position < children.count ? children[position].range.start.utf16Offset - start : length
            if end > cursor, let gap = gapText(from: cursor, to: min(end, length)) {
                label += "{\(position):\(gap.utf16.count):\(gap)}"
            }
            if position < children.count {
                cursor = max(cursor, children[position].range.end.utf16Offset - start)
            }
        }
        return label.isEmpty ? nil : label
    }

    /// The normalized text between two UTF-16 offsets into the node's text, or nil when it is empty or blank.
    private func gapText(from lower: Int, to upper: Int) -> String? {
        let units = text.utf16
        guard lower < upper,
              let first = units.index(units.startIndex, offsetBy: lower, limitedBy: units.endIndex),
              let last = units.index(first, offsetBy: upper - lower, limitedBy: units.endIndex)
        else { return nil }
        let gap = String(decoding: units[first ..< last], as: UTF16.self)
        if Self.literalContentKinds.contains(kind) {
            return gap
        }
        let words = Self.codeWords(gap)
        return words.isEmpty ? nil : words
    }

    /// Code's words, one space apart: whitespace and line continuations, a backslash ending a line, separate them.
    private static func codeWords(_ code: String) -> String {
        var words = ""
        var separated = false
        let scalars = Array(code.unicodeScalars)
        var index = 0
        func isLineBreak(at position: Int) -> Bool {
            position < scalars.count && (scalars[position] == "\n" || scalars[position] == "\r")
        }
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            if scalar == "\\", isLineBreak(at: index) {
                // `\r\n` is one line break.
                let isCRLF = scalars[index] == "\r" && index + 1 < scalars.count && scalars[index + 1] == "\n"
                index += isCRLF ? 2 : 1
                separated = true
            } else if scalar.properties.isWhitespace {
                separated = true
            } else {
                if separated, !words.isEmpty {
                    words += " "
                }
                separated = false
                words.unicodeScalars.append(scalar)
            }
        }
        return words
    }
}
