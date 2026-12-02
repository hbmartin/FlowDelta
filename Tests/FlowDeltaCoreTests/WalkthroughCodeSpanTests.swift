import FlowDeltaCore
import XCTest

final class WalkthroughCodeSpanTests: XCTestCase {
    func testEveryNewlineBecomesASpace() {
        XCTAssertEqual(FlowWalkthrough.code("a\nb\r\nc\rd"), "`a b c d`", "CRLF is one newline")
        XCTAssertEqual(FlowWalkthrough.code("e\u{2028}f\u{2029}g\u{85}h\u{B}i\u{C}j"), "`e f g h i j`")
        XCTAssertEqual(FlowWalkthrough.code("`\r\n"), "`` `  ``", "A trailing backtick is still padded")
    }

    func testAnEmptyLabelIsAPlaceholderSpan() {
        XCTAssertEqual(FlowWalkthrough.code(""), "`\"\"`")
        XCTAssertEqual(FlowWalkthrough.code(nil), "`\"\"`")
        XCTAssertEqual(FlowWalkthrough.code(" "), "` `", "Whitespace is not empty")
    }
}
