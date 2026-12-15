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

    /// In Swift "\r\n" is one `Character`, so a patch of CRLF source once joined a body line to the next hunk's header
    /// and lost that hunk. Git writes its own lines with LF, and the source's lines keep their CR.
    func testCRLFSourceKeepsEveryHunk() throws {
        let lf = """
        diff --git a/Sources/Order.swift b/Sources/Order.swift
        --- a/Sources/Order.swift
        +++ b/Sources/Order.swift
        @@ -2 +2 @@ struct Order {
        -    var weight: Int
        +    var weight: Double
        @@ -9,0 +10,2 @@ func ship() {
        +    log()
        +    send()

        """
        let crlf = lf.replacingOccurrences(of: "Int\n", with: "Int\r\n")
            .replacingOccurrences(of: "Double\n", with: "Double\r\n")
            .replacingOccurrences(of: "log()\n", with: "log()\r\n")
            .replacingOccurrences(of: "send()\n", with: "send()\r\n")

        let expected = try XCTUnwrap(UnifiedDiffParser().parse(lf).first)
        let patch = try XCTUnwrap(UnifiedDiffParser().parse(crlf).first)

        XCTAssertEqual(patch.hunks.count, 2)
        XCTAssertEqual(patch.hunks.map(\.oldLines), expected.hunks.map(\.oldLines))
        XCTAssertEqual(patch.hunks.map(\.newLines), expected.hunks.map(\.newLines))
        XCTAssertEqual(patch.hunks.map(\.context), ["struct Order {", "func ship() {"])
        XCTAssertEqual(patch.hunks[0].lines, ["-    var weight: Int\r", "+    var weight: Double\r"])
        XCTAssertEqual(patch.hunks[1].lines, ["+    log()\r", "+    send()\r", ""])
    }

    /// A patch saved with CRLF throughout still names its paths and reads its headers.
    func testCRLFHeadersAndPathsLoseTheirCarriageReturn() throws {
        let value = "diff --git a/A.swift b/A.swift\r\n--- a/A.swift\r\n+++ b/A.swift\r\n@@ -1 +1 @@ f\r\n-a\r\n+b\r\n"
        let patch = try XCTUnwrap(UnifiedDiffParser().parse(value).first)

        XCTAssertEqual(patch.oldPath, "A.swift")
        XCTAssertEqual(patch.newPath, "A.swift")
        XCTAssertEqual(patch.hunks.map(\.context), ["f"])
        XCTAssertEqual(patch.hunks.map(\.newLines), [.init(start: 1, count: 1)])
        XCTAssertEqual(patch.hunks[0].lines, ["-a\r", "+b\r", ""])
    }

    /// A CR inside a line is source text, not a line ending.
    func testCarriageReturnInsideALineIsKept() throws {
        let hunks = try XCTUnwrap(UnifiedDiffParser().parse("@@ -1 +1 @@\n-a\rb\n+a\rc").first?.hunks)

        XCTAssertEqual(hunks.map(\.lines), [["-a\rb", "+a\rc"]])
    }

    func testHunkHeaderRejectsNonASCIIDigits() {
        // ICU's \d matches Arabic-Indic digits, but Int(_:) does not read them.
        let header = "@@ -\u{0661},2 +1 @@ 😀"
        XCTAssertThrowsError(try UnifiedDiffParser().parse(header)) { error in
            XCTAssertEqual(error as? UnifiedDiffParserError, .malformedHunkHeader(header))
        }
    }
}
