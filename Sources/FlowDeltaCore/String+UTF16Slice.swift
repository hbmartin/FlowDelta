package extension String {
    /// The text between two UTF-16 offsets, decoded as `NSString.substring(with:)` decodes it: an offset inside a
    /// surrogate pair leaves U+FFFD for the unpaired half. Offsets outside the string are clamped to it.
    func utf16Substring(_ range: Range<Int>) -> String {
        let units = utf16
        let lowerOffset = Swift.max(0, range.lowerBound)
        let lower = units.index(units.startIndex, offsetBy: lowerOffset, limitedBy: units.endIndex) ?? units.endIndex
        let length = Swift.max(0, range.upperBound - lowerOffset)
        let upper = units.index(lower, offsetBy: length, limitedBy: units.endIndex) ?? units.endIndex
        return String(decoding: units[lower ..< upper], as: UTF16.self)
    }
}
