import FlowDeltaCore
import XCTest

/// Pins hunk headers whose groups were once read through `NSString`, so UTF-16 slicing keeps every result.
final class UnifiedDiffParserPortabilityTests: XCTestCase {
    func testHunkContextKeepsNonBMPText() throws {
        let value = """
        diff --git a/Sources/🎉.swift b/Sources/🎉.swift
        --- a/Sources/🎉.swift
        +++ b/Sources/🎉.swift
        @@ -12,3 +12,4 @@ func 𝔘👍🏽(e\u{301}: String) -> String { "🇺🇸"
         keep()
        +added("😀")
        @@ -40 +41 @@\u{1F600}
        -old()
        +new()
        """
        let patch = try XCTUnwrap(UnifiedDiffParser().parse(value).first)

        XCTAssertEqual(patch.oldPath, "Sources/🎉.swift")
        XCTAssertEqual(patch.newPath, "Sources/🎉.swift")
        XCTAssertEqual(patch.hunks.map(\.context), ["func 𝔘👍🏽(e\u{301}: String) -> String { \"🇺🇸\"", "😀"])
        XCTAssertEqual(patch.hunks.map(\.oldLines), [.init(start: 12, count: 3), .init(start: 40, count: 1)])
        XCTAssertEqual(patch.hunks.map(\.newLines), [.init(start: 12, count: 4), .init(start: 41, count: 1)])
        XCTAssertEqual(patch.hunks[0].lines, [" keep()", "+added(\"😀\")"])
    }

    func testHunkHeaderReadsLargeLineNumbersAndEmptyContext() throws {
        let hunks = try XCTUnwrap(UnifiedDiffParser().parse("@@ -123456789,0 +987654321,22 @@\n+x").first?.hunks)

        XCTAssertEqual(hunks.map(\.oldLines), [.init(start: 123_456_789, count: 0)])
        XCTAssertEqual(hunks.map(\.newLines), [.init(start: 987_654_321, count: 22)])
        XCTAssertEqual(hunks.map(\.context), [""])
    }

    func testHunkHeaderRejectsNonASCIIDigits() {
        // ICU's \d matches Arabic-Indic digits, but Int(_:) does not read them.
        let header = "@@ -\u{0661},2 +1 @@ 😀"
        XCTAssertThrowsError(try UnifiedDiffParser().parse(header)) { error in
            XCTAssertEqual(error as? UnifiedDiffParserError, .malformedHunkHeader(header))
        }
    }
}
