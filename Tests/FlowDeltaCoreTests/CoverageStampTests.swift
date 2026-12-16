import FlowDeltaCore
import XCTest

/// Coverage says what source it was recorded for: a revision, a digest of each file's text, and lcov's checksum of
/// each line. Stamps survive merging when they agree and become a value no source matches when they do not.
final class CoverageStampTests: XCTestCase {
    // MARK: Line checksums

    func testLineChecksumsAreTheOnesLCOVWrites() {
        // From `printf '%s' LINE | openssl md5 -binary | base64 | tr -d '='`, and Perl's `md5_base64` after lcov's
        // `chomp` and `s/\r//`.
        let expected: [(String, String)] = [
            ("let x = 1", "Y2tS7dm8HuHXQkpaDD6Aew"),
            ("let x = 1\r", "Y2tS7dm8HuHXQkpaDD6Aew"),
            ("    return sum", "7B5I0xwsoeBxJpbThMM0Vw"),
            ("let s = \"Grüße 🌍\"", "WRsugjbfvy8Nk0qgNm3uMg"),
            ("", "1B2M2Y8AsgTpgAmY7PhCfg"),
            ("\r", "1B2M2Y8AsgTpgAmY7PhCfg"),
            // Only the first carriage return goes.
            ("a\rb\r", "df5ynNo+d779XvEdqpfxhQ")
        ]
        for (line, checksum) in expected {
            XCTAssertEqual(LCOVParser.checksum(ofLine: Substring(line).utf8), checksum, line.debugDescription)
        }
    }

    func testChecksumLinesSplitAtEachLineFeed() {
        let lines = LCOVParser.checksumLines(of: "func f() {\r\n    go()\n}\n")
        XCTAssertEqual(lines.map { String(Substring($0)) }, ["func f() {\r", "    go()", "}", ""])
        XCTAssertEqual(LCOVParser.checksum(ofLine: lines[0]), LCOVParser.checksum(ofLine: Substring("func f() {").utf8))
        XCTAssertEqual(LCOVParser.checksumLines(of: "").count, 1)
    }

    /// A host can learn, before it has a report, whether checksummed coverage describes a text: the first line
    /// whose checksum differs, or that the text lacks, or nil when all agree or none has a checksum.
    func testTheFirstLineDifferingFromItsChecksumIsFound() {
        let text = "let x = 1\n    return sum\n"
        let checksum = { (line: String) in LCOVParser.checksum(ofLine: Substring(line).utf8) }
        let agreeing = FileCoverage(path: "a.swift", lines: [
            LineCoverage(line: 0, hits: 1, checksum: checksum("let x = 1")),
            LineCoverage(line: 1, hits: 0, checksum: checksum("    return sum")),
            LineCoverage(line: 2, hits: 0)
        ])
        XCTAssertNil(agreeing.firstLineDifferingFromChecksums(in: text))
        XCTAssertNil(
            FileCoverage(path: "a.swift", lines: [LineCoverage(line: 9, hits: 1)])
                .firstLineDifferingFromChecksums(in: text),
            "Without checksums nothing can differ"
        )

        let edited = FileCoverage(path: "a.swift", lines: [
            LineCoverage(line: 0, hits: 1, checksum: checksum("let x = 1")),
            LineCoverage(line: 1, hits: 0, checksum: checksum("    return total"))
        ])
        XCTAssertEqual(edited.firstLineDifferingFromChecksums(in: text), 1)

        let longer = FileCoverage(path: "a.swift", lines: [LineCoverage(line: 5, hits: 1, checksum: checksum(""))])
        XCTAssertEqual(longer.firstLineDifferingFromChecksums(in: text), 5, "A line past the end differs")
    }

    func testLineChecksumsMergeIntoAValueNoLineMatches() {
        let first = "Y2tS7dm8HuHXQkpaDD6Aew"
        let second = "7B5I0xwsoeBxJpbThMM0Vw"
        let third = "1B2M2Y8AsgTpgAmY7PhCfg"
        func merged(_ checksums: [String?]) -> String? {
            FileCoverage(
                path: "a.swift",
                lines: checksums.map { LineCoverage(line: 0, hits: 1, checksum: $0) }
            ).lines.first?.checksum
        }

        XCTAssertEqual(merged([first, first]), first)
        XCTAssertEqual(merged([nil, first, nil]), first)
        XCTAssertNil(merged([nil, nil]))
        XCTAssertEqual(merged([first, second]), "\(second),\(first)")
        XCTAssertEqual(merged([second, nil, first]), "\(second),\(first)")
        // Merging is the same in any order, and a merged value stays one that matches no line.
        let all = "\(third),\(second),\(first)"
        XCTAssertEqual(merged([first, second, third]), all)
        XCTAssertEqual(merged([third, first, second, first]), all)
        let runs = CoverageData(files: [FileCoverage(path: "a.swift", lines: [
            LineCoverage(line: 0, hits: 1, checksum: first),
            LineCoverage(line: 0, hits: 2, checksum: second)
        ])])
        let other = CoverageData(files: [FileCoverage(path: "a.swift", lines: [
            LineCoverage(line: 0, hits: 0, checksum: first)
        ])])
        XCTAssertEqual(runs.merging(other), other.merging(runs))
        XCTAssertEqual(runs.merging(other).files.first?.lines, [
            LineCoverage(line: 0, hits: 3, checksum: "\(second),\(first)")
        ])
    }

    func testLineChecksumsSurviveMatchingSpellingsToAChangedFile() {
        let data = CoverageData(files: [
            FileCoverage(path: "./src/a.swift", lines: [LineCoverage(line: 0, hits: 1, checksum: "x")]),
            FileCoverage(path: "src/a.swift", lines: [
                LineCoverage(line: 0, hits: 2, checksum: "x"),
                LineCoverage(line: 1, hits: 0, checksum: "y")
            ])
        ])
        let resolution = CoveragePathResolver().resolve(["src/a.swift"], in: data)
        XCTAssertEqual(resolution.match(for: "src/a.swift")?.coveragePaths, ["./src/a.swift", "src/a.swift"])
        XCTAssertEqual(resolution.coverage(for: "src/a.swift")?.lines, [
            LineCoverage(line: 0, hits: 3, checksum: "x"),
            LineCoverage(line: 1, hits: 0, checksum: "y")
        ])
    }

    func testSourceDigestsSurviveMatchingSpellingsToAChangedFile() {
        let data = CoverageData(files: [
            FileCoverage(path: "./src/a.swift", lines: [LineCoverage(line: 0, hits: 1)], sourceDigest: "d"),
            FileCoverage(path: "/repo/src/a.swift", lines: [LineCoverage(line: 0, hits: 1)]),
            FileCoverage(path: "./src/b.swift", lines: [LineCoverage(line: 0, hits: 1)], sourceDigest: "e"),
            FileCoverage(path: "src/b.swift", lines: [LineCoverage(line: 0, hits: 1)], sourceDigest: "f")
        ])
        let resolution = CoveragePathResolver(root: "/repo").resolve(["src/a.swift", "src/b.swift"], in: data)
        XCTAssertEqual(resolution.coverage(for: "src/a.swift")?.sourceDigest, "d")
        XCTAssertEqual(resolution.coverage(for: "src/b.swift")?.sourceDigest, "e,f")
    }

    // MARK: Source digests

    func testSourceDigestIsTheSHA256OfTheText() {
        // From `printf … | shasum -a 256`.
        XCTAssertEqual(
            FileCoverage.sourceDigest(of: "func stale() {\n    go()\n}"),
            "0e0f2471a5df4654a34ab703e4a2ae5a34146787a599cef3eebc26ff99c1f4a7"
        )
        XCTAssertEqual(
            FileCoverage.sourceDigest(of: ""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
    }

    func testSourceDigestsMergeLikeChecksums() {
        let digest = FileCoverage.sourceDigest(of: "a")
        let other = FileCoverage.sourceDigest(of: "b")
        func file(_ digest: String?, line: Int = 0) -> FileCoverage {
            FileCoverage(path: "a.swift", lines: [LineCoverage(line: line, hits: 1)], sourceDigest: digest)
        }

        XCTAssertEqual(CoverageData(files: [file(digest), file(digest, line: 1)]).files.first?.sourceDigest, digest)
        XCTAssertEqual(CoverageData(files: [file(nil), file(digest)]).files.first?.sourceDigest, digest)
        XCTAssertEqual(CoverageData(files: [file(digest), file(nil)]).files.first?.sourceDigest, digest)
        XCTAssertNil(CoverageData(files: [file(nil), file(nil)]).files.first?.sourceDigest)
        let conflict = CoverageData(files: [file(other), file(digest)])
        XCTAssertEqual(conflict.files.first?.sourceDigest, [digest, other].sorted().joined(separator: ","))
        XCTAssertEqual(conflict.files.first?.lines.count, 1, "Lines merge as before")
        XCTAssertEqual(CoverageData(files: [file(digest), file(other)]), conflict)

        let renamed = FileCoverage(path: "src/a.swift", merging: [file(digest), file(nil, line: 2)])
        XCTAssertEqual(renamed.path, "src/a.swift")
        XCTAssertEqual(renamed.sourceDigest, digest)
        XCTAssertEqual(renamed.lines.map(\.line), [0, 2])
        XCTAssertNil(FileCoverage(path: "a.swift", merging: []).sourceDigest)
    }

    func testEmptyStampsCountAsNone() {
        XCTAssertNil(LineCoverage(line: 0, hits: 1, checksum: "").checksum)
        XCTAssertNil(FileCoverage(path: "a.swift", lines: [], sourceDigest: "").sourceDigest)
        XCTAssertEqual(LineCoverage(line: 0, hits: 1, checksum: ""), LineCoverage(line: 0, hits: 1))
    }

    // MARK: Revisions

    func testARevisionSurvivesMergingOnlyWhenBothSidesNameIt() {
        let head = RevisionIdentity(String(repeating: "a", count: 40))
        let files = [FileCoverage(path: "a.swift", lines: [LineCoverage(line: 0, hits: 1)])]
        let atHead = CoverageData(files: files, revision: head)

        XCTAssertNil(CoverageData(files: files).revision)
        XCTAssertEqual(atHead.revision, head)
        XCTAssertEqual(atHead.merging(CoverageData(files: [], revision: head)).revision, head)
        XCTAssertEqual(
            atHead.merging(CoverageData(files: [], revision: .workingTree)).revision,
            RevisionIdentity("WORKTREE," + head.value),
            "Two revisions merge into one that matches neither"
        )
        XCTAssertNil(atHead.merging(CoverageData(files: [])).revision)
        XCTAssertNil(CoverageData(files: []).merging(atHead).revision)
        XCTAssertEqual(atHead.merging(atHead).files.first?.lines, [LineCoverage(line: 0, hits: 2)])
    }

    // MARK: JSON

    func testStampsRoundTripThroughJSONAndAreLeftOutWhenMissing() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let stamped = CoverageData(
            files: [FileCoverage(
                path: "a.swift",
                lines: [LineCoverage(line: 0, hits: 1, checksum: "Y2tS7dm8HuHXQkpaDD6Aew")],
                sourceDigest: FileCoverage.sourceDigest(of: "let x = 1")
            )],
            revision: .index
        )
        let json = try XCTUnwrap(String(data: encoder.encode(stamped), encoding: .utf8))
        XCTAssertTrue(json.contains(#""checksum":"Y2tS7dm8HuHXQkpaDD6Aew""#), json)
        XCTAssertTrue(json.contains(#""revision":{"value":"INDEX"}"#), json)
        XCTAssertTrue(json.contains(#""sourceDigest":""#), json)
        XCTAssertEqual(try JSONDecoder().decode(CoverageData.self, from: Data(json.utf8)), stamped)

        let plain = CoverageData(files: [FileCoverage(path: "a.swift", lines: [LineCoverage(line: 0, hits: 1)])])
        let plainJSON = try XCTUnwrap(String(data: encoder.encode(plain), encoding: .utf8))
        XCTAssertEqual(plainJSON, #"{"files":[{"branches":[],"lines":[{"hits":1,"line":0}],"path":"a.swift"}]}"#)
    }

    func testJSONWrittenBeforeStampsStillDecodes() throws {
        // Coverage JSON as FlowDelta wrote it before revisions, digests and checksums.
        let json = """
        {"files":[{"branches":[{"block":"0","branch":"1","line":0}],"lines":[{"hits":1,"line":0},\
        {"hits":2,"isPartial":true,"line":1}],"path":"a.js"}]}
        """
        let data = try JSONDecoder().decode(CoverageData.self, from: Data(json.utf8))
        XCTAssertNil(data.revision)
        XCTAssertEqual(data, CoverageData(files: [FileCoverage(
            path: "a.js",
            lines: [LineCoverage(line: 0, hits: 1), LineCoverage(line: 1, hits: 2, isPartial: true)],
            branches: [BranchCoverage(line: 0, block: "0", branch: "1", taken: nil)]
        )]))
        XCTAssertNil(data.files.first?.sourceDigest)
        XCTAssertEqual(data.files.first?.lines.map(\.checksum), [nil, nil])
    }
}
