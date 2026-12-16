import FlowDeltaCore
import Foundation
import XCTest

/// Follow-ups to the review of #91: a quoted path's octal escapes stand for any byte, including those of a CJK file
/// name.
final class PR91CoverageDiffTests: XCTestCase {
    // MARK: Quoted paths

    /// Git writes each byte of a path outside ASCII as three octal digits. The bytes of a CJK character run from
    /// `\344` up, past what a byte holds before its last digit is read as a number.
    func testOctalEscapesOfEveryByteAreUnquoted() {
        func unquoted(_ quoted: String) -> String? {
            UnifiedDiffParser.unquoted(Substring(quoted).utf8)
        }
        XCTAssertEqual(unquoted(#""\344\270\255.swift""#), "\u{4E2D}.swift")
        XCTAssertEqual(unquoted(#""a/\347\225\214.swift""#), "a/\u{754C}.swift")
        XCTAssertEqual(unquoted(#""\377\320\000""#), nil, "Bytes that are not UTF-8 are no path")
        XCTAssertEqual(unquoted(#""\101\102""#), "AB")
        XCTAssertEqual(UnifiedDiffParser.headerPath(#""b/\377.swift""#), #""b/\377.swift""#)
    }

    func testAPatchOfACJKFileNameReadsItsPaths() throws {
        let diff = #"""
        diff --git "a/\347\225\214.swift" "b/\347\225\214.swift"
        index 1111111..2222222 100644
        --- "a/\347\225\214.swift"
        +++ "b/\347\225\214.swift"
        @@ -2 +2 @@ let a = 1
        -let b = 2
        +let b = 3

        """#
        let patch = try XCTUnwrap(UnifiedDiffParser().parse(diff).first)
        XCTAssertEqual(patch.oldPath, "\u{754C}.swift")
        XCTAssertEqual(patch.newPath, "\u{754C}.swift")
        XCTAssertEqual(patch.hunks.map(\.newLines), [DiffLineSpan(start: 2, count: 1)])
    }
}
