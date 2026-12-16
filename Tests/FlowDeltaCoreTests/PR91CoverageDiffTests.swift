import FlowDeltaCore
import Foundation
import XCTest

/// Follow-ups to the review of #91: a quoted path's octal escapes stand for any byte, including those of a CJK file
/// name, a hunk heading is opaque text, whatever characters it holds, and an exclusive root at the repository's root
/// places the paths under it there only.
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

    // MARK: Hunk headings

    /// Git ends a hunk header with the line it finds before the hunk, as it is. Characters that a regular expression
    /// reads as line terminators, such as a form feed in a Python comment, are part of the heading, not its end.
    func testAHeadingHoldingLineTerminatorsIsOpaqueText() throws {
        for separator in ["\u{0C}", "\u{0B}", "\u{2028}", "\u{2029}", "\u{0085}", "\r"] {
            let heading = "value = 1  # note\(separator)more"
            let diff = "diff --git a/a.py b/a.py\n--- a/a.py\n+++ b/a.py\n@@ -2 +2,3 @@ \(heading)\n-x = 1\n+x = 2\n"
            let patch = try XCTUnwrap(UnifiedDiffParser().parse(diff).first, separator.debugDescription)
            XCTAssertEqual(patch.hunks.map(\.context), [heading], separator.debugDescription)
            XCTAssertEqual(patch.hunks.map(\.oldLines), [DiffLineSpan(start: 2, count: 1)], separator.debugDescription)
            XCTAssertEqual(patch.hunks.map(\.newLines), [DiffLineSpan(start: 2, count: 3)], separator.debugDescription)
            XCTAssertEqual(patch.hunks.first?.lines, ["-x = 1", "+x = 2", ""], separator.debugDescription)
        }
        let trailing = try XCTUnwrap(UnifiedDiffParser().parse("@@ -1 +1 @@ end\u{2028}\n+x\n").first?.hunks)
        XCTAssertEqual(trailing.map(\.context), ["end\u{2028}"])
        let crlf = try XCTUnwrap(UnifiedDiffParser().parse("@@ -1 +1 @@ a\u{0C}b\r\n+x\r\n").first?.hunks)
        XCTAssertEqual(crlf.map(\.context), ["a\u{0C}b"], "A carriage return that ends the header is git's")
    }

    /// Only the spans are read; a header without them is still malformed.
    func testAHeaderWithoutSpansIsStillMalformed() {
        for header in ["@@ -a +1 @@ x", "@@ -1 +1\u{0C} @@", "@@\u{0C}-1 +1 @@"] {
            XCTAssertThrowsError(try UnifiedDiffParser().parse(header + "\n+x\n"), header.debugDescription) { error in
                XCTAssertEqual(error as? UnifiedDiffParserError, .malformedHunkHeader(header))
            }
        }
    }

    // MARK: Exclusive roots

    /// An exclusive root says where every path under its prefix is, even at the repository's root: the path it reads
    /// takes only the changed file with its components, not one that the path names as written, nor one by suffix.
    func testAnExclusiveRootAtTheRepositoryRootMatchesItsPathsThereOnly() {
        func resolved(_ paths: [String], root: CoverageRoot) -> CoveragePathResolution {
            CoveragePathResolver(roots: [root]).resolve(paths, in: CoverageData(files: [
                FileCoverage(path: "/ci/checkout/lib/a.swift", lines: [LineCoverage(line: 1, hits: 1)])
            ]))
        }
        for exclusive in [
            CoverageRoot(prefix: "/ci/checkout", exclusive: true),
            CoverageRoot(prefix: "/ci/checkout/", directory: ".", exclusive: true)
        ] {
            XCTAssertTrue(exclusive.isExclusive)
            let nested = resolved(["nested/lib/a.swift"], root: exclusive)
            XCTAssertEqual(nested.matches, [])
            XCTAssertEqual(nested.diagnostics.map(\.path), ["nested/lib/a.swift"])
            XCTAssertEqual(nested.diagnostics.map(\.code), [.unmatchedFile])
            XCTAssertEqual(
                resolved(["ci/checkout/lib/a.swift", "lib/a.swift", "nested/lib/a.swift"], root: exclusive).matches,
                [CoveragePathMatch(path: "lib/a.swift", coveragePaths: ["/ci/checkout/lib/a.swift"], kind: .root)]
            )
        }
        let bare = CoverageRoot(prefix: "/ci/checkout")
        XCTAssertFalse(bare.isExclusive)
        XCTAssertEqual(
            resolved(["nested/lib/a.swift"], root: bare).matches,
            [CoveragePathMatch(path: "nested/lib/a.swift", coveragePaths: ["/ci/checkout/lib/a.swift"], kind: .suffix)]
        )
        XCTAssertEqual(
            resolved(["ci/checkout/lib/a.swift", "lib/a.swift"], root: bare).matches,
            [CoveragePathMatch(
                path: "ci/checkout/lib/a.swift",
                coveragePaths: ["/ci/checkout/lib/a.swift"],
                kind: .exact
            )]
        )
        XCTAssertEqual(CoveragePathResolver(root: "/ci").roots.map(\.isExclusive), [false])
        XCTAssertEqual(FlowCoverageOptions(root: "/ci").roots.map(\.isExclusive), [false])
    }
}
