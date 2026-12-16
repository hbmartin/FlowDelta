import FlowDeltaCore
import Foundation
import XCTest

/// Follow-ups to the reviews of #87 and #88: parses stop in a cancelled task whatever the text holds, coverage
/// decodes as its initializers build it, merged runs keep their disagreements, every supported producer's line
/// checksums read as fresh, a root with a directory decides where the paths under it live, and a file reads only
/// the hunks of the patches that name it.
final class PR88CoverageFollowupTests: XCTestCase {
    // MARK: Cancellation

    /// Text without records needs no parse, but the caller asked for one in a cancelled task, so it learns of the
    /// cancellation rather than of empty coverage.
    func testBlankTextDetectedInACancelledTaskThrows() async {
        for text in ["", "\n\n  \r\n", "\u{FEFF}", String(repeating: "\n", count: 10000)] {
            let (started, resume) = AsyncStream<Void>.makeStream()
            let task = Task { () throws -> CoverageData in
                for await _ in started {}
                return try CoverageFormat.parse(detecting: text)
            }
            task.cancel()
            resume.finish()
            do {
                let data = try await task.value
                XCTFail("The parse of \(text.prefix(8).debugDescription) finished in a cancelled task: \(data)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
    }

    func testDetectionReadsOnlyUpToTheFirstRecord() {
        XCTAssertEqual(CoverageFormat.detect("\u{FEFF}\n \r\n\tmode: set\nnot a record"), .goCoverProfile)
        XCTAssertEqual(CoverageFormat.detect("\n\nSF:a.swift\nmode: set"), .lcov)
        XCTAssertNil(CoverageFormat.detect("\n  \n"))
        XCTAssertNil(CoverageFormat.detect("\nnot a record\nSF:a.swift"))
        XCTAssertThrowsError(try CoverageFormat.parse(detecting: "\nnot a record\nSF:a.swift")) { error in
            XCTAssertEqual(error as? CoverageParseError, CoverageParseError(reason: .unrecognizedFormat, line: 1))
        }
    }

    // MARK: Decoding

    /// Decoded coverage is what its initializers would build: a line below 0 is refused, and everything else is
    /// clamped, normalized, merged and sorted as the initializers do it.
    func testCoverageDecodesThroughItsInitializers() throws {
        let json = """
        {"files": [
          {"path": "b.go", "lines": [{"line": 2, "hits": 1}], "branches": []},
          {"path": "a.js", "sourceDigest": "",
           "lines": [
             {"line": 3, "hits": -4, "isPartial": true, "checksum": ""},
             {"line": 1, "hits": 2, "isPartial": false, "checksum": "x"},
             {"line": 1, "hits": 3, "isPartial": true, "checksum": "x"}
           ],
           "branches": [
             {"line": 1, "block": "0", "branch": "1", "taken": -2},
             {"line": 0, "block": "0", "branch": "0", "taken": 1},
             {"line": 0, "block": "0", "branch": "0", "taken": 2}
           ]},
          {"path": "b.go", "lines": [{"line": 2, "hits": 4}], "branches": []}
        ], "revision": {"value": "c1"}}
        """
        let decoded = try JSONDecoder().decode(CoverageData.self, from: Data(json.utf8))
        let built = CoverageData(
            files: [
                FileCoverage(path: "b.go", lines: [LineCoverage(line: 2, hits: 1)]),
                FileCoverage(
                    path: "a.js",
                    lines: [
                        LineCoverage(line: 3, hits: -4, isPartial: true, checksum: ""),
                        LineCoverage(line: 1, hits: 2, checksum: "x"),
                        LineCoverage(line: 1, hits: 3, isPartial: true, checksum: "x")
                    ],
                    branches: [
                        BranchCoverage(line: 1, block: "0", branch: "1", taken: -2),
                        BranchCoverage(line: 0, block: "0", branch: "0", taken: 1),
                        BranchCoverage(line: 0, block: "0", branch: "0", taken: 2)
                    ],
                    sourceDigest: ""
                ),
                FileCoverage(path: "b.go", lines: [LineCoverage(line: 2, hits: 4)])
            ],
            revision: RevisionIdentity("c1")
        )
        XCTAssertEqual(decoded, built)
        XCTAssertEqual(decoded.files.map(\.path), ["a.js", "b.go"])
        let file = try XCTUnwrap(decoded.file(at: "a.js"))
        XCTAssertNil(file.sourceDigest)
        XCTAssertEqual(file.lines, [
            LineCoverage(line: 1, hits: 5, isPartial: false, checksum: "x"),
            LineCoverage(line: 3, hits: 0)
        ])
        XCTAssertEqual(file.branches.map(\.taken), [3, 0])
        XCTAssertEqual(decoded.file(at: "b.go")?.lines, [LineCoverage(line: 2, hits: 5)])
    }

    func testDecodingRefusesALineBelowZero() {
        let line = #"{"line": -1, "hits": 1}"#
        let branch = #"{"line": -1, "block": "0", "branch": "0"}"#
        let file = #"{"path": "a.js", "lines": [\#(line)], "branches": []}"#
        for (type, json) in [
            ("LineCoverage", line),
            ("BranchCoverage", branch),
            ("FileCoverage", file),
            ("CoverageData", #"{"files": [\#(file)]}"#)
        ] {
            XCTAssertThrowsError(try decode(type, json), type) { error in
                guard case DecodingError.dataCorrupted = error else {
                    return XCTFail("\(type): \(error)")
                }
            }
        }
        XCTAssertNoThrow(try decode("LineCoverage", #"{"line": 0, "hits": 1}"#))
        XCTAssertNoThrow(try decode("BranchCoverage", #"{"line": 0, "block": "0", "branch": "0"}"#))
    }

    /// Coverage the initializers built encodes as it did before decoding went through them.
    func testEncodingIsUnchanged() throws {
        let data = CoverageData(
            files: [FileCoverage(
                path: "a.js",
                lines: [LineCoverage(line: 0, hits: 1), LineCoverage(line: 1, hits: 2, isPartial: true, checksum: "c")],
                branches: [BranchCoverage(line: 0, block: "0", branch: "1", taken: nil)],
                sourceDigest: "d"
            )],
            revision: RevisionIdentity("r")
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try XCTUnwrap(String(data: encoder.encode(data), encoding: .utf8))
        XCTAssertEqual(
            json,
            #"{"files":[{"branches":[{"block":"0","branch":"1","line":0}],"lines":[{"hits":1,"line":0},"#
                + #"{"checksum":"c","hits":2,"isPartial":true,"line":1}],"path":"a.js","sourceDigest":"d"}],"#
                + #""revision":{"value":"r"}}"#
        )
        XCTAssertEqual(try JSONDecoder().decode(CoverageData.self, from: Data(json.utf8)), data)
    }

    private func decode(_ type: String, _ json: String) throws {
        let data = Data(json.utf8)
        switch type {
        case "LineCoverage": _ = try JSONDecoder().decode(LineCoverage.self, from: data)
        case "BranchCoverage": _ = try JSONDecoder().decode(BranchCoverage.self, from: data)
        case "FileCoverage": _ = try JSONDecoder().decode(FileCoverage.self, from: data)
        default: _ = try JSONDecoder().decode(CoverageData.self, from: data)
        }
    }

    // MARK: Merged revisions

    /// Runs at two different revisions merge into a revision that names both and matches neither, so a report at
    /// either one reads the merged coverage as stale rather than counting the other run's hits.
    func testRunsAtDifferentRevisionsMergeIntoAStaleRevision() {
        let lines = [LineCoverage(line: 1, hits: 1)]
        let stale = CoverageData(
            files: [FileCoverage(path: "Sources/Stale.swift", lines: lines)],
            revision: .init("c0")
        )
        let current = CoverageData(
            files: [FileCoverage(path: "Sources/Stale.swift", lines: [LineCoverage(line: 1, hits: 0)])],
            revision: RevisionIdentity("target")
        )

        let merged = stale.merging(current)
        XCTAssertEqual(merged.revision, RevisionIdentity("c0,target"))
        XCTAssertEqual(current.merging(stale), merged)
        let report = FlowCoverageReport(report: Self.report(text: "func stale() {\n    go()\n}"), coverage: merged)
        XCTAssertEqual(report.functions.flatMap(\.nodes).map(\.status), [.unknown])
        XCTAssertEqual(report.diagnostics.map(\.code), [.staleFile])
        XCTAssertEqual(
            report.diagnostics.first?.message,
            "Coverage for Sources/Stale.swift (Sources/Stale.swift) was recorded at several revisions (revision c0, "
                + "revision target), but the target is revision target. The coverage is stale, so the file's changes "
                + "have unknown coverage."
        )

        let index = CoverageData(files: [], revision: .index)
        let three = merged.merging(index)
        XCTAssertEqual(three.revision, RevisionIdentity("INDEX,c0,target"))
        XCTAssertEqual(three, stale.merging(current.merging(index)), "Merging is associative")
        XCTAssertEqual(three.merging(stale).revision, three.revision)
        XCTAssertEqual(stale.merging(stale).revision, stale.revision)
        XCTAssertNil(stale.merging(CoverageData(files: [])).revision, "An unknown revision stays unknown")
        XCTAssertNil(CoverageData(files: []).merging(current).revision)
    }

    // MARK: Line checksums

    /// lcov 1.16's geninfo, reading gcov's intermediate format, checksums the source file's lines after only
    /// `chomp`, so a CRLF line keeps its carriage return. An unchanged CRLF file is still fresh.
    func testLCOV116ChecksumsOfAnUnchangedCRLFFileAreFresh() throws {
        // Perl's `md5_base64("func stale() {\r")` and `md5_base64("    go()\r")`.
        let tracefile = "SF:Sources/Stale.swift\nDA:1,1,TGRe/J0ris8w9WOh9ic78Q\nDA:2,1,nQavtRQ/7o3OmLiw/y6Q3Q\n"
            + "end_of_record\n"
        let coverage = try CoverageFormat.parse(detecting: tracefile)
        let fresh = FlowCoverageReport(report: Self.report(text: "func stale() {\r\n    go()\r\n}"), coverage: coverage)
        XCTAssertEqual(fresh.diagnostics, [])
        XCTAssertEqual(fresh.functions.flatMap(\.nodes).map(\.status), [.covered])

        let edited = FlowCoverageReport(
            report: Self.report(text: "func stale() {\r\n    run()\r\n}"),
            coverage: coverage
        )
        XCTAssertEqual(edited.diagnostics.map(\.code), [.staleFile])
        XCTAssertEqual(edited.functions.flatMap(\.nodes).map(\.status), [.unknown])
    }

    /// coverage.py reads a form feed as a space and a CRLF ending as LF before it checksums a line, so a line that
    /// holds a form feed is still fresh, with LF or CRLF endings.
    func testCoveragePyChecksumsOfAFormFeedLineAreFresh() throws {
        // `base64(md5("    go()"))` without `=`: coverage.py's checksum of `\f   go()`.
        let tracefile = "SF:Sources/Stale.swift\nDA:2,1,lpEvBL9ccZlMvZFZaDvP8w\nend_of_record\n"
        let coverage = try CoverageFormat.parse(detecting: tracefile)
        for text in ["func stale() {\n\u{0C}   go()\n}", "func stale() {\r\n\u{0C}   go()\r\n}"] {
            let fresh = FlowCoverageReport(report: Self.report(text: text), coverage: coverage)
            XCTAssertEqual(fresh.diagnostics, [], text.debugDescription)
            XCTAssertEqual(fresh.functions.flatMap(\.nodes).map(\.status), [.covered], text.debugDescription)
        }
        let edited = FlowCoverageReport(
            report: Self.report(text: "func stale() {\n\u{0C}  go()\n}"),
            coverage: coverage
        )
        XCTAssertEqual(edited.diagnostics.map(\.code), [.staleFile])
    }

    func testEachProducersChecksumOfALineMatchesIt() {
        // From Python's `base64.b64encode(hashlib.md5(line).digest()).rstrip(b"=")` over each convention's bytes.
        let line = Substring("\u{0C}   go()\r").utf8
        XCTAssertEqual(LCOVParser.checksum(ofLine: line, convention: .lcov), "Qb3sMg1Oqj/ySCQBriN2QQ")
        XCTAssertEqual(
            LCOVParser.checksum(ofLine: line, convention: .lcovKeepingCarriageReturns),
            "WE4BBIK0XIrxeRjd53Xq8Q"
        )
        XCTAssertEqual(LCOVParser.checksum(ofLine: line, convention: .coveragePy), "lpEvBL9ccZlMvZFZaDvP8w")
        for checksum in ["Qb3sMg1Oqj/ySCQBriN2QQ", "WE4BBIK0XIrxeRjd53Xq8Q", "lpEvBL9ccZlMvZFZaDvP8w"] {
            XCTAssertTrue(LCOVParser.checksum(checksum, matchesLine: line), checksum)
        }
        // Merged checksums match when each does, as records of the line by different producers merge.
        XCTAssertTrue(LCOVParser.checksum("Qb3sMg1Oqj/ySCQBriN2QQ,lpEvBL9ccZlMvZFZaDvP8w", matchesLine: line))
        XCTAssertFalse(LCOVParser.checksum("PJM2w+MlLGvtGcH6xqwYDA,lpEvBL9ccZlMvZFZaDvP8w", matchesLine: line))
        XCTAssertFalse(LCOVParser.checksum("PJM2w+MlLGvtGcH6xqwYDA", matchesLine: line))
        // Without a carriage return or form feed, every producer writes the same checksum.
        let plain = Substring("    go()").utf8
        XCTAssertEqual(
            Set(LCOVParser.LineChecksumConvention.allCases.map { LCOVParser.checksum(ofLine: plain, convention: $0) }),
            ["lpEvBL9ccZlMvZFZaDvP8w"]
        )
        // coverage.py drops only a carriage return that ends the line; lcov 2 drops the first.
        let interior = Substring("a\rb\r").utf8
        XCTAssertEqual(LCOVParser.checksum(ofLine: interior, convention: .lcov), "df5ynNo+d779XvEdqpfxhQ")
        XCTAssertEqual(LCOVParser.checksum(ofLine: interior, convention: .coveragePy), "ITKzvaANYOUnhSCBZL/xyA")
    }

    // MARK: Authoritative roots

    /// A root with a directory says where the paths under its prefix live, so a path it reads that names no changed
    /// file is not offered to another file by suffix.
    func testAPathARootWithADirectoryReadsIsNotMatchedBySuffix() {
        let roots = [CoverageRoot(prefix: "example.com/tools", directory: "nested/lib")]
        let coverage = CoverageData(files: [FileCoverage(path: "example.com/tools/a.go", lines: [
            LineCoverage(line: 1, hits: 1)
        ])])
        let resolution = CoveragePathResolver(roots: roots).resolve(["lib/a.go"], in: coverage)
        XCTAssertEqual(resolution.matches, [])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile])
        XCTAssertEqual(resolution.diagnostics.first?.coveragePaths, [])

        let report = FlowCoverageReport(
            report: Self.report(text: "package lib\n    go()\n", path: "lib/a.go"),
            coverage: coverage,
            options: FlowCoverageOptions(roots: roots)
        )
        XCTAssertEqual(report.files, [])
        XCTAssertEqual(report.functions.flatMap(\.nodes).map(\.status), [.unknown], "lib/a.go takes no hits")

        let underTheRoot = CoveragePathResolver(roots: roots).resolve(["nested/lib/a.go", "lib/a.go"], in: coverage)
        XCTAssertEqual(
            underTheRoot.matches,
            [CoveragePathMatch(path: "nested/lib/a.go", coveragePaths: ["example.com/tools/a.go"], kind: .root)]
        )
    }

    /// An absolute path under a root with a directory is read there, even when as written it names a changed file.
    func testAnAbsolutePathARootWithADirectoryLeadsIsReadUnderIt() {
        let coverage = CoverageData(files: [FileCoverage(
            path: "/ci/src/a.go",
            lines: [LineCoverage(line: 1, hits: 1)]
        )])
        let resolution = CoveragePathResolver(roots: [CoverageRoot(prefix: "/ci/src", directory: "pkg")])
            .resolve(["ci/src/a.go", "pkg/a.go"], in: coverage)
        XCTAssertEqual(
            resolution.matches,
            [CoveragePathMatch(path: "pkg/a.go", coveragePaths: ["/ci/src/a.go"], kind: .root)]
        )
        XCTAssertEqual(resolution.diagnostics.map(\.path), ["ci/src/a.go"])
    }

    /// A root at the repository's root only strips a prefix, as before: a path naming a changed file as written
    /// stays so, and a path it reads can still match by suffix.
    func testARootAtTheRepositoryRootKeepsItsShortcutAndSuffixMatching() {
        func resolved(_ paths: [String], _ coverage: String, root: CoverageRoot) -> CoveragePathResolution {
            CoveragePathResolver(roots: [root]).resolve(paths, in: CoverageData(files: [
                FileCoverage(path: coverage, lines: [LineCoverage(line: 1, hits: 1)])
            ]))
        }
        for root in [CoverageRoot(prefix: "/ci"), CoverageRoot(prefix: "/ci", directory: "./")] {
            XCTAssertEqual(
                resolved(["ci/src/a.go", "src/a.go"], "/ci/src/a.go", root: root).matches,
                [CoveragePathMatch(path: "ci/src/a.go", coveragePaths: ["/ci/src/a.go"], kind: .exact)]
            )
            XCTAssertEqual(
                resolved(["src/a.go"], "/ci/x/src/a.go", root: root).matches,
                [CoveragePathMatch(path: "src/a.go", coveragePaths: ["/ci/x/src/a.go"], kind: .suffix)]
            )
        }
    }

    // MARK: A file's hunks

    /// When `Value.swift` became a directory holding `Value.swift/Child.swift`, git's diff for the path
    /// `Value.swift` holds both patches.
    private static let replacedByADirectory = """
    diff --git a/Value.swift b/Value.swift
    deleted file mode 100644
    --- a/Value.swift
    +++ /dev/null
    @@ -1,2 +0,0 @@
    -let a = 1
    -let b = 2
    diff --git a/Value.swift/Child.swift b/Value.swift/Child.swift
    new file mode 100644
    --- /dev/null
    +++ b/Value.swift/Child.swift
    @@ -0,0 +1 @@
    +struct Child {}

    """

    func testAFileReadsTheHunksOfThePatchesThatNameIt() throws {
        let patches = try UnifiedDiffParser().parse(Self.replacedByADirectory)
        let deletion = UnifiedFilePatch.hunks(in: patches, oldPath: "Value.swift", newPath: nil)
        XCTAssertEqual(deletion.map(\.oldLines), [DiffLineSpan(start: 1, count: 2)])
        let addition = UnifiedFilePatch.hunks(in: patches, oldPath: nil, newPath: "Value.swift/Child.swift")
        XCTAssertEqual(addition.map(\.newLines), [DiffLineSpan(start: 1, count: 1)])
        XCTAssertTrue(patches[0].names(oldPath: "Value.swift", newPath: "Other.swift"))
        XCTAssertFalse(patches[0].names(oldPath: nil, newPath: "Value.swift"))
        XCTAssertFalse(patches[1].names(oldPath: nil, newPath: nil))

        XCTAssertEqual(
            UnifiedFilePatch.hunks(in: patches, oldPath: "Other.swift", newPath: "Other.swift").count,
            2,
            "When no patch names the file, every hunk is its"
        )
        let bare = try UnifiedDiffParser().parse("@@ -1 +1 @@\n-a\n+b\n")
        XCTAssertEqual(UnifiedFilePatch.hunks(in: bare, oldPath: "Value.swift", newPath: "Value.swift").count, 1)
    }

    /// Git quotes a path that holds a double quote, a backslash, a control character or a byte outside ASCII, and
    /// the parser reads the path it stands for.
    func testQuotedHeaderPathsAreUnquoted() throws {
        let diff = "diff --git \"a/Na\\303\\257ve \\\"q\\\".swift\" \"b/Na\\303\\257ve \\\"q\\\".swift\"\n"
            + "--- \"a/Na\\303\\257ve \\\"q\\\".swift\"\t\n+++ \"b/Na\\303\\257ve \\\"q\\\".swift\"\t\n"
            + "@@ -1 +1 @@\n-a\n+b\n"
        let patch = try XCTUnwrap(UnifiedDiffParser().parse(diff).first)
        XCTAssertEqual(patch.oldPath, "Na\u{EF}ve \"q\".swift")
        XCTAssertEqual(patch.newPath, "Na\u{EF}ve \"q\".swift")
        let escapes = try XCTUnwrap(UnifiedDiffParser().parse("+++ \"b/t\\tn\\nb\\\\.swift\"\n").first)
        XCTAssertEqual(escapes.newPath, "t\tn\nb\\.swift")
        let unclosed = try XCTUnwrap(UnifiedDiffParser().parse("+++ \"b/open.swift\n").first)
        XCTAssertEqual(unclosed.newPath, "\"b/open.swift", "A quote that does not close is read as written")
    }

    /// The stack planner reads only the hunks of the file's own patch, so a file replaced by a directory does not
    /// take the hunk of the file under it.
    func testTheStackPlannerReadsOnlyTheFilesOwnHunks() {
        let value = StackFixture.change(.removed, "value", path: "Value.swift", lines: 0 ... 1)
        let child = StackFixture.change(.added, "child", path: "Value.swift/Child.swift", lines: 0 ... 0)
        let report = StackFixture.report(
            [
                StackFixture.File(oldPath: "Value.swift", newPath: nil, [value], diff: Self.replacedByADirectory),
                StackFixture.File(oldPath: nil, newPath: "Value.swift/Child.swift", [child], diff: """
                diff --git a/Value.swift/Child.swift b/Value.swift/Child.swift
                --- /dev/null
                +++ b/Value.swift/Child.swift
                @@ -0,0 +1 @@
                +struct Child {}

                """)
            ],
            concerns: [
                StackFixture.concern("one", .behavioral, [value]),
                StackFixture.concern("two", .behavioral, [child])
            ]
        )
        let plan = FlowStackPlanner.plan(report, alignment: .hunks)
        let hunks = plan.slices.flatMap(\.hunks) + plan.sharedHunks
        XCTAssertEqual(hunks.filter { $0.path == "Value.swift" }.map(\.oldLines), [DiffLineSpan(start: 1, count: 2)])
        XCTAssertEqual(hunks.filter { $0.path == "Value.swift" }.map(\.newLines), [DiffLineSpan(start: 0, count: 0)])
        XCTAssertEqual(hunks.count { $0.path == "Value.swift/Child.swift" }, 1)
        XCTAssertEqual(plan.diagnostics, [])
    }

    /// The gutter of each side still reads the hunks of the patches that name the side's path.
    func testTheGutterReadsTheHunksOfItsSidesPatch() throws {
        let removed = Self.report(text: "let a = 1\nlet b = 2\n", path: "Value.swift")
        let file = removed.files[0]
        let deleted = FileFlowDelta(
            comparison: FileComparison(old: file.comparison.old, new: nil, unifiedDiff: Self.replacedByADirectory),
            entityChanges: [],
            functionDeltas: []
        )
        let marks = try XCTUnwrap(FlowSourceMarks(file: deleted, side: .base))
        XCTAssertEqual(marks.marks, [FlowSourceMark(kind: .removed, line: 0), FlowSourceMark(kind: .removed, line: 1)])
    }

    // MARK: Fixtures

    /// A report whose one change, `go()`, is on line 1 of `Sources/Stale.swift`, with `text` on both sides.
    static func report(text: String, path: String = "Sources/Stale.swift") -> RevisionFlowDeltaReport {
        func snapshot(_ revision: String) -> SourceSnapshot {
            SourceSnapshot(path: path, revision: RevisionIdentity(revision), language: .swift, text: text)
        }
        func location(_ line: Int, _ column: Int) -> SourceLocation {
            SourceLocation(
                utf8Offset: line * 100 + column,
                utf16Offset: line * 100 + column,
                line: line,
                utf16Column: column
            )
        }
        let range = SourceRange(start: location(0, 0), end: location(0, 0))
        let entity = SourceEntity(
            id: StableID(rawValue: "entity-stale"),
            kind: .function,
            name: "stale",
            qualifiedName: "stale",
            path: path,
            range: range,
            body: SyntaxNode(id: StableID(rawValue: "body-stale"), kind: "body", range: range, text: "")
        )
        let node = FlowNode(
            id: StableID(rawValue: "new-go()"),
            kind: .basicBlock,
            label: "go()",
            sourceRanges: [SourceRange(start: location(1, 4), end: location(1, 8))],
            sourceOrder: 1
        )
        let function = FunctionFlowDelta(
            id: StableID(rawValue: "function-stale"),
            entityChange: EntityChange(kind: .modified, old: entity, new: entity, confidence: nil),
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: [FlowNodeDelta(id: StableID(rawValue: "delta-go()"), old: nil, new: node, state: .added)],
            edges: []
        )
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [FileFlowDelta(
                comparison: FileComparison(old: snapshot("base"), new: snapshot("target")),
                entityChanges: [],
                functionDeltas: [function]
            )]
        )
    }
}
