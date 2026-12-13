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

    private static func isHighSurrogate(_ unit: UInt16) -> Bool {
        (0xD800 ... 0xDBFF).contains(unit)
    }

    private static func isLowSurrogate(_ unit: UInt16) -> Bool {
        (0xDC00 ... 0xDFFF).contains(unit)
    }
}
