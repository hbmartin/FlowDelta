import FlowDeltaCore
import Foundation
import XCTest

/// Follow-ups to the review of #91: a quoted path's octal escapes stand for any byte, including those of a CJK file
/// name, a side's prefix is dropped before a combining mark, a hunk heading is opaque text whatever characters it
/// holds, an exclusive root at the repository's root places the paths under it there only, and fresh traces stay
/// fresh when their line checksums merge, and checking a checksum hashes its line only as it needs to.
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

    /// A file name that starts with a combining mark joins it to the `/` of the side's prefix as one `Character`,
    /// and the prefix is still dropped, whether git quotes the name or not.
    func testASideIsDroppedBeforeANameStartingWithACombiningMark() throws {
        for (old, new) in [
            ("a/\u{301}Value.swift", "b/\u{301}Value.swift"),
            (#""a/\314\201Value.swift""#, #""b/\314\201Value.swift""#)
        ] {
            let diff = "diff --git \(old) \(new)\n--- \(old)\n+++ \(new)\n@@ -1 +1 @@\n-a\n+b\n"
            let patch = try XCTUnwrap(UnifiedDiffParser().parse(diff).first)
            XCTAssertEqual(patch.oldPath, "\u{301}Value.swift", old)
            XCTAssertEqual(patch.newPath, "\u{301}Value.swift", new)
        }
        XCTAssertEqual(UnifiedDiffParser.path("a/\u{301}x", droppingPrefix: "a/"), "\u{301}x")
        XCTAssertNil(UnifiedDiffParser.path("b/x", droppingPrefix: "a/"))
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

    // MARK: Merged line checksums

    /// lcov 1.16 keeps a CRLF line's carriage return in its checksum and lcov 2 leaves it out, so each trace of an
    /// unchanged CRLF file is fresh. Merged, each line holds both checksums, and each still matches the line.
    func testTracesOfOneCRLFFileByTwoConventionsStayFreshMerged() throws {
        // Perl's `md5_base64` of each line with its carriage return, as lcov 1.16 hashes it, and without, as lcov 2.
        let lcov116 = "SF:Sources/Stale.swift\nDA:1,1,TGRe/J0ris8w9WOh9ic78Q\nDA:2,1,nQavtRQ/7o3OmLiw/y6Q3Q\n"
            + "end_of_record\n"
        let lcov2 = "SF:Sources/Stale.swift\nDA:1,1,3YAa1WMFRHmkcHM6arNLHQ\nDA:2,0,lpEvBL9ccZlMvZFZaDvP8w\n"
            + "end_of_record\n"
        let text = "func stale() {\r\n    go()\r\n}"
        let merged = try CoverageFormat.parse(detecting: lcov116).merging(CoverageFormat.parse(detecting: lcov2))
        let file = try XCTUnwrap(merged.files.first)
        XCTAssertEqual(
            file.lines.map(\.checksum),
            ["3YAa1WMFRHmkcHM6arNLHQ,TGRe/J0ris8w9WOh9ic78Q", "lpEvBL9ccZlMvZFZaDvP8w,nQavtRQ/7o3OmLiw/y6Q3Q"]
        )
        XCTAssertNil(file.firstLineDifferingFromChecksums(in: text))
        let fresh = FlowCoverageReport(report: PR88CoverageFollowupTests.report(text: text), coverage: merged)
        XCTAssertEqual(fresh.diagnostics, [])
        XCTAssertEqual(fresh.functions.flatMap(\.nodes).map(\.status), [.covered])

        let edited = FlowCoverageReport(
            report: PR88CoverageFollowupTests.report(text: "func stale() {\r\n    run()\r\n}"),
            coverage: merged
        )
        XCTAssertEqual(edited.diagnostics.map(\.code), [.staleFile])
    }

    /// A merged checksum matches a line only when every checksum in it does, by any supported convention.
    func testAMergedChecksumWithOneWrongPartIsStale() throws {
        let line = Substring("    go()\r").utf8
        XCTAssertTrue(LCOVParser.checksum("lpEvBL9ccZlMvZFZaDvP8w,nQavtRQ/7o3OmLiw/y6Q3Q", matchesLine: line))
        XCTAssertTrue(LCOVParser.checksum("nQavtRQ/7o3OmLiw/y6Q3Q", matchesLine: line))
        // `md5_base64("    run()")`, the checksum of another line.
        XCTAssertFalse(LCOVParser.checksum("LdjAbLrxMZB2pMbXOtihdQ,lpEvBL9ccZlMvZFZaDvP8w", matchesLine: line))
        XCTAssertFalse(LCOVParser.checksum("lpEvBL9ccZlMvZFZaDvP8w,", matchesLine: line), "An empty part is none")
        XCTAssertFalse(LCOVParser.checksum("", matchesLine: line))

        let other = "SF:Sources/Stale.swift\nDA:2,1,LdjAbLrxMZB2pMbXOtihdQ\nend_of_record\n"
        let fresh = "SF:Sources/Stale.swift\nDA:2,1,nQavtRQ/7o3OmLiw/y6Q3Q\nend_of_record\n"
        let merged = try CoverageFormat.parse(detecting: fresh).merging(CoverageFormat.parse(detecting: other))
        let file = try XCTUnwrap(merged.files.first)
        XCTAssertEqual(file.firstLineDifferingFromChecksums(in: "func stale() {\r\n    go()\r\n}"), 1)
    }

    /// A checksum is compared first with the line's lcov checksum, which every tool writes for a line without a
    /// carriage return or form feed, and lcov 2 and coverage.py both write for a line that ends with a carriage
    /// return, so such a line is hashed once. Only a part that is not lcov's checksum of a line with a carriage
    /// return or form feed hashes it by another convention, each at most once.
    func testMatchingAChecksumHashesTheLineOnlyAsItNeeds() {
        typealias Convention = LCOVParser.LineChecksumConvention
        func hashes(_ checksum: String, _ line: String, _ matches: Bool) -> [Convention] {
            let bytes = Substring(line).utf8
            var conventions: [Convention] = []
            let matched = LCOVParser.checksum(checksum, matchesLine: bytes) { convention in
                conventions.append(convention)
                return LCOVParser.checksum(ofLine: bytes, convention: convention)
            }
            XCTAssertEqual(matched, matches, "\(checksum) for \(line.debugDescription)")
            return conventions
        }
        // `md5_base64` of `    go()`, of `    go()\r`, and of `    run()`, another line.
        let (lcov, keepingCarriageReturn, other) = (
            "lpEvBL9ccZlMvZFZaDvP8w",
            "nQavtRQ/7o3OmLiw/y6Q3Q",
            "LdjAbLrxMZB2pMbXOtihdQ"
        )
        let (lf, crlf) = ("    go()", "    go()\r")
        XCTAssertEqual(hashes(lcov, lf, true), [.lcov])
        XCTAssertEqual(hashes(other, lf, false), [.lcov])
        XCTAssertEqual(hashes(lcov, crlf, true), [.lcov])
        XCTAssertEqual(hashes(keepingCarriageReturn, crlf, true), [.lcov, .lcovKeepingCarriageReturns])
        XCTAssertEqual(hashes("\(keepingCarriageReturn),\(lcov)", crlf, true), [.lcov, .lcovKeepingCarriageReturns])
        XCTAssertEqual(hashes(other, crlf, false), Convention.allCases)
        // Each part a different convention's, for a line where all three differ: each is hashed once.
        let formFed = "\u{0C}   go()\r"
        XCTAssertEqual(hashes("WE4BBIK0XIrxeRjd53Xq8Q,lpEvBL9ccZlMvZFZaDvP8w", formFed, true), Convention.allCases)
        XCTAssertEqual(hashes("Qb3sMg1Oqj/ySCQBriN2QQ,\(other)", formFed, false), Convention.allCases)
    }
}
