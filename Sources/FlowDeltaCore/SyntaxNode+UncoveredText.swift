import Foundation

/// Source text inside an inner syntax node that none of its children covers, normalized as the structural digests
/// read it.
public struct UncoveredText: Hashable, Sendable {
    /// The number of children before the text.
    public let position: Int
    public let text: String
}

public extension SyntaxNode {
    /// Kinds whose uncovered text is literal content, so its whitespace counts: Python's string contents and
    /// format specifiers, and Swift's escaped characters, raw strings and `#warning` or `#error` messages.
    ///
    /// The digests read syntax without knowing its language, so these kinds sit here rather than in a language's
    /// noise rules; no other supported grammar uses them.
    static let literalContentKinds: Set<String> = [
        "string_content", "format_specifier", "str_escaped_char", "raw_string_literal", "diagnostic"
    ]

    /// The text of an inner node that none of its children covers, as `structuralDigest` reads it, or nil when
    /// there is none. A grammar leaves text out of every child when it hides the token that holds it, such as the
    /// plain characters of a Python string between two escapes, the digits of a Swift `\u{…}`, Swift's `throws`
    /// before a thrown type, or a Swift `;`.
    ///
    /// Each kept gap in `uncoveredText` is written as `{position:length:text}`, with its UTF-16 length, so the label
    /// is unambiguous. A Python self-documenting interpolation, `{v = }`, adds `{=:length:text}` with its expression
    /// and `=` as written, since its output prints them. A node with neither has no label and keeps the digest it
    /// had before uncovered text was read.
    var uncoveredTextLabel: String? {
        guard !children.isEmpty else { return nil }
        var label = uncoveredText.map { "{\($0.position):\($0.text.utf16.count):\($0.text)}" }.joined()
        if let echo = selfDocumentingText {
            label += "{=:\(echo.utf16.count):\(echo)}"
        }
        return label.isEmpty ? nil : label
    }

    /// Each gap of an inner node, before the first child, between two children or after the last, read the way
    /// leaves are. In `literalContentKinds` it is kept as written, like a named leaf, with `\r\n` read as `\n`.
    /// Elsewhere it is code, where whitespace, a line continuation and a `;` only separate words: runs of them
    /// become one space and the ends are trimmed. Gaps left empty are dropped.
    var uncoveredText: [UncoveredText] {
        guard !children.isEmpty else { return [] }
        let start = range.start.utf16Offset
        let length = range.end.utf16Offset - start
        let isLiteral = Self.literalContentKinds.contains(kind)
        var result: [UncoveredText] = []
        var cursor = 0
        for position in 0 ... children.count {
            let end = position < children.count ? children[position].range.start.utf16Offset - start : length
            // Most gaps are the spaces and line breaks between tokens, which code reads as nothing.
            if let units = sourceUnits(from: cursor, to: min(end, length)),
               isLiteral || units.contains(where: { $0 != 32 && $0 != 10 && $0 != 9 && $0 != 13 })
            {
                let gap = String(decoding: units, as: UTF16.self)
                let text = isLiteral ? Self.unifyingLineBreaks(gap) : Self.codeWords(gap)
                if !text.isEmpty {
                    result.append(UncoveredText(position: position, text: text))
                }
            }
            if position < children.count {
                cursor = max(cursor, children[position].range.end.utf16Offset - start)
            }
        }
        return result
    }

    /// `text` with each `\r\n` read as `\n`, as Python, Swift, Go raw strings and JavaScript templates read the line
    /// breaks in a literal.
    static func unifyingLineBreaks(_ text: String) -> String {
        text.utf8.contains(13) ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
    }

    /// For a Python interpolation `{expression=}`, the text after `{` through the `=` and the whitespace after it,
    /// as written: `f"{v = }"` prints `v = ` before the value.
    private var selfDocumentingText: String? {
        guard kind == "interpolation", let open = children.first, open.text == "{",
              let sign = children.firstIndex(where: { !$0.isNamed && $0.text == "=" })
        else { return nil }
        let start = range.start.utf16Offset
        let end = sign + 1 < children.count ? children[sign + 1].range.start : children[sign].range.end
        return sourceUnits(from: open.range.end.utf16Offset - start, to: end.utf16Offset - start)
            .map { Self.unifyingLineBreaks(String(decoding: $0, as: UTF16.self)) }
    }

    /// The node's text between two UTF-16 offsets into it, or nil when the range is empty or outside the text.
    private func sourceUnits(from lower: Int, to upper: Int) -> Substring.UTF16View? {
        let units = text.utf16
        guard lower >= 0, lower < upper,
              let first = units.index(units.startIndex, offsetBy: lower, limitedBy: units.endIndex),
              let last = units.index(first, offsetBy: upper - lower, limitedBy: units.endIndex)
        else { return nil }
        return units[first ..< last]
    }

    /// Code's words, one space apart. Whitespace, a `;` and a line continuation, a backslash ending a line, separate
    /// them.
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
            } else if scalar.properties.isWhitespace || scalar == ";" {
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
