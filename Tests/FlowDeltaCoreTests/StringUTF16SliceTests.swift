import FlowDeltaCore
import XCTest

final class StringUTF16SliceTests: XCTestCase {
    func testSlicesByUTF16OffsetsAcrossNonBMPScalars() {
        let text = "a😀b👍🏽e\u{301}🇺🇸"

        XCTAssertEqual(text.utf16Substring(1 ..< 3), "😀")
        XCTAssertEqual(text.utf16Substring(3 ..< 6), "b👍")
        XCTAssertEqual(text.utf16Substring(6 ..< 8), "🏽")
        XCTAssertEqual(text.utf16Substring(8 ..< 9), "e")
        XCTAssertEqual(text.utf16Substring(9 ..< 14), "\u{301}🇺🇸")
        XCTAssertEqual(text.utf16Substring(0 ..< 0), "")
    }

    func testReplacesUnpairedSurrogatesAsNSStringDoes() {
        let text = "a😀b𝔘"

        XCTAssertEqual(text.utf16Substring(1 ..< 2), "\u{FFFD}")
        XCTAssertEqual(text.utf16Substring(2 ..< 4), "\u{FFFD}b")
        XCTAssertEqual(text.utf16Substring(2 ..< 5), "\u{FFFD}b\u{FFFD}")
    }

    func testClampsOffsetsToTheString() {
        let text = "😀ok"

        XCTAssertEqual(text.utf16Substring(-3 ..< 2), "😀")
        XCTAssertEqual(text.utf16Substring(2 ..< 99), "ok")
        XCTAssertEqual(text.utf16Substring(40 ..< 99), "")
        XCTAssertEqual(text.utf16Substring(-9 ..< -1), "")
    }
}
