import FlowDeltaExport
import XCTest

final class DisplayWidthTests: XCTestCase {
    func testASCIITakesOneColumnPerCharacter() {
        XCTAssertEqual(DisplayWidth.columns(of: "review(\"quoted\")"), 16)
        XCTAssertEqual(DisplayWidth.columns(of: ""), 0)
    }

    func testEastAsianWideAndFullwidthTakeTwoColumns() {
        XCTAssertEqual(DisplayWidth.columns(of: "日本語"), 6)
        XCTAssertEqual(DisplayWidth.columns(of: "한국어"), 6)
        XCTAssertEqual(DisplayWidth.columns(of: "ＡＢ"), 4, "Fullwidth Latin")
        XCTAssertEqual(DisplayWidth.columns(of: "表a"), 3)
        XCTAssertEqual(DisplayWidth.columns(of: "\u{20000}"), 2, "CJK Extension B")
        XCTAssertEqual(DisplayWidth.columns(of: "\u{1100}\u{1161}\u{11A8}"), 2, "A conjoining jamo syllable")
        XCTAssertEqual(DisplayWidth.columns(of: "…"), 1, "Ambiguous width counts as narrow")
    }

    func testEmojiPresentationTakesTwoColumnsPerCluster() {
        XCTAssertEqual(DisplayWidth.columns(of: "😀"), 2)
        XCTAssertEqual(DisplayWidth.columns(of: "👨‍👩‍👧‍👦"), 2, "ZWJ sequence")
        XCTAssertEqual(DisplayWidth.columns(of: "🇯🇵"), 2, "Flag")
        XCTAssertEqual(DisplayWidth.columns(of: "👍🏽"), 2, "Skin tone modifier")
        XCTAssertEqual(DisplayWidth.columns(of: "❤\u{FE0F}"), 2, "Text emoji with emoji presentation selector")
        XCTAssertEqual(DisplayWidth.columns(of: "1\u{FE0F}\u{20E3}"), 2, "Keycap")
        XCTAssertEqual(DisplayWidth.columns(of: "❤"), 1, "Text presentation by default")
        XCTAssertEqual(DisplayWidth.columns(of: "a😀b"), 4)
    }

    func testCombiningZeroWidthAndControlTakeNoColumns() {
        XCTAssertEqual(DisplayWidth.columns(of: "e\u{301}"), 1)
        XCTAssertEqual(DisplayWidth.columns(of: "a\u{308}\u{301}"), 1)
        XCTAssertEqual(DisplayWidth.columns(of: "\u{301}"), 0, "A lone combining mark")
        XCTAssertEqual(DisplayWidth.columns(of: "a\u{200B}b"), 2, "Zero width space")
        XCTAssertEqual(DisplayWidth.columns(of: "\u{200D}"), 0, "A lone zero width joiner")
        XCTAssertEqual(DisplayWidth.columns(of: "\t\u{1B}\u{7F}\r\n"), 0, "Controls")
        XCTAssertEqual(DisplayWidth.columns(of: "\u{FEFF}x"), 1, "Byte order mark")
    }

    func testTruncateEndsInAnEllipsisWithinTheWidth() {
        XCTAssertEqual(DisplayWidth.truncate("abcdef", toWidth: 6), "abcdef")
        XCTAssertEqual(DisplayWidth.truncate("abcdef", toWidth: 4), "abc…")
        XCTAssertEqual(DisplayWidth.truncate("abcdef", toWidth: 1), "…")
        XCTAssertEqual(DisplayWidth.truncate("abcdef", toWidth: 0), "")
        XCTAssertEqual(DisplayWidth.truncate("abcdef", toWidth: -3), "")
        XCTAssertEqual(DisplayWidth.truncate("日本語テキスト", toWidth: 7), "日本語…")
        XCTAssertEqual(DisplayWidth.truncate("日本語テキスト", toWidth: 6), "日本…", "A wide character never straddles")
        XCTAssertEqual(DisplayWidth.truncate("ab\u{200B}", toWidth: 2), "ab\u{200B}", "Fits once zero width counts")
    }

    func testTruncateNeverSplitsAGraphemeCluster() {
        let family = "👨‍👩‍👧‍👦"
        let truncated = DisplayWidth.truncate(family + family, toWidth: 3)
        XCTAssertEqual(truncated, family + "…")
        XCTAssertEqual(Array(truncated.unicodeScalars.dropLast()), Array(family.unicodeScalars))

        let accented = DisplayWidth.truncate("e\u{301}e\u{301}e\u{301}", toWidth: 2)
        XCTAssertEqual(Array(accented.unicodeScalars), ["e", "\u{301}", "…"])
        XCTAssertEqual(DisplayWidth.truncate("🇯🇵🇯🇵", toWidth: 3), "🇯🇵…")
    }

    func testPadFillsToTheDisplayWidth() {
        XCTAssertEqual(DisplayWidth.pad("日本", toWidth: 6), "日本  ")
        XCTAssertEqual(DisplayWidth.pad("e\u{301}", toWidth: 3), "e\u{301}  ")
        XCTAssertEqual(DisplayWidth.pad("abc", toWidth: 2), "abc", "Wider text is left as is")
    }
}
