/// Text measured and made safe for a monospaced terminal, shared by every plain-text rendering in the package:
/// FlowDeltaExport's `DisplayWidth` and `TextTable`, and the explanation and path text FlowDeltaUI also shows.
///
/// **Width.** Text is measured per grapheme cluster. A cluster takes 0 columns when every scalar in it is a combining
/// mark, a control or line separator, or an invisible format character (zero width space and joiners, directional
/// marks, embeddings and isolates, the word joiner and invisible operators, the byte order mark, variation selectors
/// and tag characters). Other format characters, such as U+00AD SOFT HYPHEN or U+0600 ARABIC NUMBER SIGN, take a
/// column. An emoji cluster that ends in the text presentation selector U+FE0E takes 1 column. Otherwise a cluster
/// takes 2 columns when it has emoji presentation (an emoji presentation scalar, or an emoji followed by U+FE0F) or
/// when its first visible scalar is East Asian Wide or Fullwidth. Every other cluster, including East Asian Ambiguous
/// ones such as "…", takes 1 column.
///
/// **Escaping.** Control characters (C0, DEL and C1), line and paragraph separators and bidirectional formatting
/// controls are written as Swift-style escapes such as `\u{1B}`, so text from a report cannot move a terminal's cursor,
/// send it a command or show text in another order than it has.
package enum TerminalText {
    /// The text a truncated string ends with.
    package static let ellipsis = "…"

    /// The columns `text` takes: the sum of its grapheme clusters' widths.
    package static func columns(of text: some StringProtocol) -> Int {
        text.reduce(0) { $0 + columns(of: $1) }
    }

    /// The columns one grapheme cluster takes: 0, 1 or 2.
    package static func columns(of character: Character) -> Int {
        if let ascii = character.asciiValue {
            return (0x20 ..< 0x7F).contains(ascii) ? 1 : 0
        }
        let scalars = character.unicodeScalars
        guard let base = scalars.first(where: { !isZeroWidth($0) }) else { return 0 }
        if scalars.last == "\u{FE0E}", base.properties.isEmoji {
            return 1
        }
        var previous: Unicode.Scalar?
        for scalar in scalars {
            if scalar.properties.isEmojiPresentation
                || (scalar == "\u{FE0F}" && previous?.properties.isEmoji == true)
            {
                return 2
            }
            previous = scalar
        }
        return isWide(base) ? 2 : 1
    }

    /// `text` cut to at most `width` columns and ended with "…", or `text` itself when it fits. Whole grapheme
    /// clusters are kept or dropped, so the result can be narrower than `width`.
    package static func truncate(_ text: String, toWidth width: Int) -> String {
        guard width > 0 else { return "" }
        guard columns(of: text) > width else { return text }
        let available = width - columns(of: ellipsis)
        var result = ""
        var used = 0
        for character in text {
            let next = columns(of: character)
            guard used + next <= available else { break }
            result.append(character)
            used += next
        }
        return result + ellipsis
    }

    /// `text` followed by enough spaces to take `width` columns. Text at least that wide is returned unchanged.
    package static func pad(_ text: String, toWidth width: Int) -> String {
        let padding = width - columns(of: text)
        return padding > 0 ? text + String(repeating: " ", count: padding) : text
    }

    /// `text` with each control character, line or paragraph separator and bidirectional formatting control written
    /// as an escape such as `\u{1B}`. The bidirectional controls are the embeddings, overrides and isolates
    /// U+202A–U+202E and U+2066–U+2069, and the marks U+200E, U+200F and U+061C. Text without any is returned
    /// unchanged.
    package static func escapingControlCharacters(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isEscaped) else { return text }
        var escaped = ""
        for scalar in text.unicodeScalars {
            if isEscaped(scalar) {
                escaped += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }

    /// `label` on one line, with runs of whitespace as one space and control characters escaped, cut to `width`
    /// columns between characters, so an escape is kept whole or left out, and ended with "…" when cut.
    package static func escapedLabel(_ label: String, toWidth width: Int) -> String {
        let text = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let escaped = escapingControlCharacters(text)
        guard columns(of: escaped) > width else { return escaped }
        let available = width - columns(of: ellipsis)
        var result = ""
        var used = 0
        for character in text {
            let piece = escapingControlCharacters(String(character))
            let pieceWidth = columns(of: piece)
            guard used + pieceWidth <= available else { break }
            result += piece
            used += pieceWidth
        }
        return result + ellipsis
    }

    // MARK: Private

    private static func isEscaped(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        case .format: isBidirectionalControl(scalar.value)
        default: false
        }
    }

    private static func isBidirectionalControl(_ value: UInt32) -> Bool {
        switch value {
        case 0x061C, 0x200E, 0x200F, 0x202A ... 0x202E, 0x2066 ... 0x2069: true
        default: false
        }
    }

    private static func isZeroWidth(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .control, .lineSeparator, .paragraphSeparator: true
        default: invisibleFormatRanges.contains { $0.contains(scalar.value) }
        }
    }

    /// The invisible format characters: U+061C ARABIC LETTER MARK, zero width space, joiners and directional marks,
    /// the directional embeddings and isolates, the word joiner and invisible operators, the byte order mark, the
    /// variation selectors and the tag characters.
    private static let invisibleFormatRanges: [ClosedRange<UInt32>] = [
        0x061C ... 0x061C, 0x200B ... 0x200F, 0x202A ... 0x202E, 0x2060 ... 0x2064, 0x2066 ... 0x2069,
        0xFE00 ... 0xFE0F, 0xFEFF ... 0xFEFF, 0xE0000 ... 0xE007F, 0xE0100 ... 0xE01EF
    ]

    /// Whether `scalar` is in `wideRanges`, by binary search over the range starts.
    private static func isWide(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        guard value >= wideRanges[0] else { return false }
        var low = 0
        var high = wideRanges.count / 2 - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if wideRanges[middle * 2] <= value {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return value <= wideRanges[low * 2 + 1]
    }

    /// The East Asian Wide (W) and Fullwidth (F) code points of Unicode 17.0.0 `EastAsianWidth.txt`, plus the
    /// unassigned code points of the blocks that file defaults to W, as sorted pairs of first and last code point.
    /// Adjacent ranges are merged.
    private static let wideRanges: [UInt32] = [
        0x1100, 0x115F, 0x231A, 0x231B, 0x2329, 0x232A, 0x23E9, 0x23EC, 0x23F0, 0x23F0, 0x23F3, 0x23F3,
        0x25FD, 0x25FE, 0x2614, 0x2615, 0x2630, 0x2637, 0x2648, 0x2653, 0x267F, 0x267F, 0x268A, 0x268F,
        0x2693, 0x2693, 0x26A1, 0x26A1, 0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4, 0x26C5, 0x26CE, 0x26CE,
        0x26D4, 0x26D4, 0x26EA, 0x26EA, 0x26F2, 0x26F3, 0x26F5, 0x26F5, 0x26FA, 0x26FA, 0x26FD, 0x26FD,
        0x2705, 0x2705, 0x270A, 0x270B, 0x2728, 0x2728, 0x274C, 0x274C, 0x274E, 0x274E, 0x2753, 0x2755,
        0x2757, 0x2757, 0x2795, 0x2797, 0x27B0, 0x27B0, 0x27BF, 0x27BF, 0x2B1B, 0x2B1C, 0x2B50, 0x2B50,
        0x2B55, 0x2B55, 0x2E80, 0x2E99, 0x2E9B, 0x2EF3, 0x2F00, 0x2FD5, 0x2FF0, 0x303E, 0x3041, 0x3096,
        0x3099, 0x30FF, 0x3105, 0x312F, 0x3131, 0x318E, 0x3190, 0x31E5, 0x31EF, 0x321E, 0x3220, 0x3247,
        0x3250, 0xA48C, 0xA490, 0xA4C6, 0xA960, 0xA97C, 0xAC00, 0xD7A3, 0xF900, 0xFAFF, 0xFE10, 0xFE19,
        0xFE30, 0xFE52, 0xFE54, 0xFE66, 0xFE68, 0xFE6B, 0xFF01, 0xFF60, 0xFFE0, 0xFFE6, 0x16FE0, 0x16FE4,
        0x16FF0, 0x16FF6, 0x17000, 0x18CD5, 0x18CFF, 0x18D1E, 0x18D80, 0x18DF2, 0x1AFF0, 0x1AFF3, 0x1AFF5, 0x1AFFB,
        0x1AFFD, 0x1AFFE, 0x1B000, 0x1B122, 0x1B132, 0x1B132, 0x1B150, 0x1B152, 0x1B155, 0x1B155, 0x1B164, 0x1B167,
        0x1B170, 0x1B2FB, 0x1D300, 0x1D356, 0x1D360, 0x1D376, 0x1F004, 0x1F004, 0x1F0CF, 0x1F0CF, 0x1F18E, 0x1F18E,
        0x1F191, 0x1F19A, 0x1F200, 0x1F202, 0x1F210, 0x1F23B, 0x1F240, 0x1F248, 0x1F250, 0x1F251, 0x1F260, 0x1F265,
        0x1F300, 0x1F320, 0x1F32D, 0x1F335, 0x1F337, 0x1F37C, 0x1F37E, 0x1F393, 0x1F3A0, 0x1F3CA, 0x1F3CF, 0x1F3D3,
        0x1F3E0, 0x1F3F0, 0x1F3F4, 0x1F3F4, 0x1F3F8, 0x1F43E, 0x1F440, 0x1F440, 0x1F442, 0x1F4FC, 0x1F4FF, 0x1F53D,
        0x1F54B, 0x1F54E, 0x1F550, 0x1F567, 0x1F57A, 0x1F57A, 0x1F595, 0x1F596, 0x1F5A4, 0x1F5A4, 0x1F5FB, 0x1F64F,
        0x1F680, 0x1F6C5, 0x1F6CC, 0x1F6CC, 0x1F6D0, 0x1F6D2, 0x1F6D5, 0x1F6D8, 0x1F6DC, 0x1F6DF, 0x1F6EB, 0x1F6EC,
        0x1F6F4, 0x1F6FC, 0x1F7E0, 0x1F7EB, 0x1F7F0, 0x1F7F0, 0x1F90C, 0x1F93A, 0x1F93C, 0x1F945, 0x1F947, 0x1F9FF,
        0x1FA70, 0x1FA7C, 0x1FA80, 0x1FA8A, 0x1FA8E, 0x1FAC6, 0x1FAC8, 0x1FAC8, 0x1FACD, 0x1FADC, 0x1FADF, 0x1FAEA,
        0x1FAEF, 0x1FAF8, 0x20000, 0x2FFFD, 0x30000, 0x3FFFD
    ]
}
