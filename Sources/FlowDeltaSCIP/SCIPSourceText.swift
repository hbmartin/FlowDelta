/// A document's text as UTF-16 code units, the unit `SourceRange` offsets count, with the start of each line.
struct SCIPSourceText {
    let units: [UInt16]
    private let lineStarts: [Int]

    init(_ text: String) {
        units = Array(text.utf16)
        var starts = [0]
        for (index, unit) in units.enumerated() where unit == 0x0A {
            starts.append(index + 1)
        }
        lineStarts = starts
    }

    /// The UTF-16 offset of a 0-based line and a character counted in `encoding`, or nil when the line is past the
    /// text's end, the character past the line's end, or inside a character.
    func offset(line: Int, character: Int, encoding: SCIPPositionEncoding) -> Int? {
        guard line < lineStarts.count else { return nil }
        let start = lineStarts[line]
        let end = line + 1 < lineStarts.count ? lineStarts[line + 1] - 1 : units.count
        if encoding == .utf16 {
            return start + character <= end ? start + character : nil
        }
        var position = start
        var counted = 0
        while counted < character {
            guard position < end else { return nil }
            let isPair = Self.isHighSurrogate(units[position]) && position + 1 < end
                && Self.isLowSurrogate(units[position + 1])
            counted += encoding == .utf32 ? 1 : isPair ? 4 : units[position] < 0x80 ? 1 : units[position] < 0x800 ? 2 :
                3
            position += isPair ? 2 : 1
        }
        return counted == character ? position : nil
    }

    /// The UTF-16 range of `range`, or nil when either end falls outside the text.
    func offsets(of range: SCIPRange, encoding: SCIPPositionEncoding) -> Range<Int>? {
        guard let start = offset(line: range.startLine, character: range.startCharacter, encoding: encoding),
              let end = offset(line: range.endLine, character: range.endCharacter, encoding: encoding),
              start <= end
        else { return nil }
        return start ..< end
    }

    func text(_ range: Range<Int>) -> String {
        String(decoding: units[range], as: UTF16.self)
    }

    /// Whether the text after `end` calls what ends there: past blanks and a Rust turbofish `::<…>` or Go type
    /// arguments `[…]`, the next character is `(`.
    func isCall(after end: Int) -> Bool {
        var position = skippingBlanks(from: end)
        if position + 2 < units.count, units[position] == colon, units[position + 1] == colon,
           units[position + 2] == less
        {
            guard let closed = closing(from: position + 2, open: less, close: greater) else { return false }
            position = skippingBlanks(from: closed)
        } else if position < units.count, units[position] == bracket {
            guard let closed = closing(from: position, open: bracket, close: closingBracket) else { return false }
            position = skippingBlanks(from: closed)
        }
        return position < units.count && units[position] == parenthesis
    }

    private func skippingBlanks(from start: Int) -> Int {
        var position = start
        while position < units.count, [0x20, 0x09, 0x0A, 0x0D].contains(units[position]) {
            position += 1
        }
        return position
    }

    /// The offset past the `close` that balances the `open` at `start`; a `->` inside does not close.
    private func closing(from start: Int, open: UInt16, close: UInt16) -> Int? {
        var depth = 0
        for position in start ..< units.count {
            if units[position] == open {
                depth += 1
            } else if units[position] == close, position == 0 || units[position - 1] != hyphen {
                depth -= 1
                if depth == 0 {
                    return position + 1
                }
            }
        }
        return nil
    }

    private static func isHighSurrogate(_ unit: UInt16) -> Bool {
        (0xD800 ... 0xDBFF).contains(unit)
    }

    private static func isLowSurrogate(_ unit: UInt16) -> Bool {
        (0xDC00 ... 0xDFFF).contains(unit)
    }

    private let colon: UInt16 = 0x3A
    private let less: UInt16 = 0x3C
    private let greater: UInt16 = 0x3E
    private let bracket: UInt16 = 0x5B
    private let closingBracket: UInt16 = 0x5D
    private let parenthesis: UInt16 = 0x28
    private let hyphen: UInt16 = 0x2D
}
