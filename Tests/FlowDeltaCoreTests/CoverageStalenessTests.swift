import FlowDeltaCore
import XCTest

/// Coverage recorded at another revision, for other source text or for other line text than the target's is stale:
/// the file's changes are unknown, and the file gets one `staleFile` diagnostic that names the first check to fail.
final class CoverageStalenessTests: XCTestCase {
    func testCoverageRecordedAtAnotherRevisionIsStale() throws {
        let lines = [LineCoverage(line: 1, hits: 1)]
        let other = CoverageData(
            files: [FileCoverage(path: "Sources/Stale.swift", lines: lines)],
            revision: .init("c0")
        )
        let coverageReport = FlowCoverageReport(report: staleReport(), coverage: other)
        XCTAssertEqual(coverageReport.files, [])
        XCTAssertEqual(coverageReport.functions.flatMap(\.nodes).map(\.status), [.unknown])
        let stale = try XCTUnwrap(coverageReport.diagnostics.first)
        XCTAssertEqual(coverageReport.diagnostics.count, 1)
        XCTAssertEqual(stale.code, .staleFile)
        XCTAssertEqual(stale.coveragePaths, ["Sources/Stale.swift"])
        XCTAssertEqual(
            stale.message,
            "Coverage for Sources/Stale.swift (Sources/Stale.swift) was recorded at revision c0, but the target is "
                + "revision target. The coverage is stale, so the file's changes have unknown coverage."
        )

        let worktree = CoverageData(files: other.files, revision: .workingTree)
        XCTAssertTrue(
            FlowCoverageReport(report: staleReport(target: .index), coverage: worktree).diagnostics.first?.message
                .contains("was recorded at the working tree, but the target is the index.") == true
        )
        let atTarget = CoverageData(files: other.files, revision: RevisionIdentity("target"))
        let applied = FlowCoverageReport(report: staleReport(), coverage: atTarget)
        XCTAssertEqual(applied.diagnostics, [])
        XCTAssertEqual(applied.files.map(\.path), ["Sources/Stale.swift"])
        XCTAssertEqual(applied.functions.flatMap(\.nodes).map(\.status), [.covered])
    }

    func testCoverageRecordedForOtherSourceTextIsStale() {
        func report(digest: String) -> FlowCoverageReport {
            FlowCoverageReport(report: staleReport(), coverage: CoverageData(files: [FileCoverage(
                path: "Sources/Stale.swift",
                lines: [LineCoverage(line: 1, hits: 0)],
                sourceDigest: digest
            )]))
        }

        let edited = report(digest: FileCoverage.sourceDigest(of: "func stale() {\n    run()\n}"))
        XCTAssertEqual(edited.files, [])
        XCTAssertEqual(edited.functions.flatMap(\.nodes).map(\.status), [.unknown])
        XCTAssertEqual(edited.diagnostics.map(\.code), [.staleFile])
        XCTAssertEqual(
            edited.diagnostics.first?.message,
            "Coverage for Sources/Stale.swift (Sources/Stale.swift) was recorded for source whose digest differs "
                + "from the file's at the target revision. The coverage is stale, so the file's changes have unknown "
                + "coverage."
        )

        let current = report(digest: "0e0f2471a5df4654a34ab703e4a2ae5a34146787a599cef3eebc26ff99c1f4a7")
        XCTAssertEqual(current.diagnostics, [])
        XCTAssertEqual(current.functions.flatMap(\.nodes).map(\.status), [.uncovered])
    }

    func testEverySpellingsDigestMustMatchTheTargetText() {
        let current = FileCoverage.sourceDigest(of: "func stale() {\n    go()\n}")
        func report(_ digests: String?...) -> FlowCoverageReport {
            let spellings = ["Sources/Stale.swift", "./Sources/Stale.swift", "/ci/repo/Sources/Stale.swift"]
            return FlowCoverageReport(
                report: staleReport(),
                coverage: CoverageData(files: zip(spellings, digests).map { path, digest in
                    FileCoverage(path: path, lines: [LineCoverage(line: 1, hits: 1)], sourceDigest: digest)
                }),
                options: FlowCoverageOptions(root: "/ci/repo")
            )
        }

        let agreeing = report(current, nil, current)
        XCTAssertEqual(agreeing.diagnostics, [])
        XCTAssertEqual(agreeing.files.first?.coveragePaths.count, 3)
        XCTAssertEqual(agreeing.functions.flatMap(\.nodes).map(\.status), [.covered])
        let disagreeing = report(nil, current, FileCoverage.sourceDigest(of: "func stale() {}"))
        XCTAssertEqual(disagreeing.diagnostics.map(\.code), [.staleFile])
        XCTAssertEqual(disagreeing.diagnostics.first?.coveragePaths.count, 3)
        XCTAssertEqual(disagreeing.functions.flatMap(\.nodes).map(\.status), [.unknown])
    }

    func testALineWhoseChecksumDiffersFromTheTargetLineIsStale() {
        // lcov's checksums of `func stale() {`, `    go()` and `    run()`.
        let header = "3YAa1WMFRHmkcHM6arNLHQ"
        let goLine = "lpEvBL9ccZlMvZFZaDvP8w"
        let runLine = "LdjAbLrxMZB2pMbXOtihdQ"
        func report(_ checksums: [String?], text: String = "func stale() {\n    go()\n}") -> FlowCoverageReport {
            FlowCoverageReport(report: staleReport(text: text), coverage: CoverageData(files: [FileCoverage(
                path: "Sources/Stale.swift",
                lines: checksums.enumerated().map { LineCoverage(line: $0.offset, hits: 1, checksum: $0.element) }
            )]))
        }

        let edited = report([header, runLine])
        XCTAssertEqual(edited.files, [])
        XCTAssertEqual(edited.functions.flatMap(\.nodes).map(\.status), [.unknown])
        XCTAssertEqual(edited.diagnostics.map(\.code), [.staleFile])
        XCTAssertEqual(
            edited.diagnostics.first?.message,
            "Coverage for Sources/Stale.swift (Sources/Stale.swift) records a checksum for line 2 that differs from "
                + "the line's at the target revision. The coverage is stale, so the file's changes have unknown "
                + "coverage."
        )
        XCTAssertEqual(report([runLine, goLine]).diagnostics.first?.message.contains("for line 1 "), true)

        for (checksums, text) in [
            ([header, goLine], "func stale() {\n    go()\n}"),
            ([nil, goLine, nil], "func stale() {\n    go()\n}"),
            ([header, goLine], "func stale() {\r\n    go()\r\n}")
        ] {
            let applied = report(checksums, text: text)
            XCTAssertEqual(applied.diagnostics, [], "\(checksums) \(text.debugDescription)")
            XCTAssertEqual(applied.functions.flatMap(\.nodes).map(\.status), [.covered], text.debugDescription)
        }

        // Two runs over different source disagree about the line, so neither describes the target.
        let runs = CoverageData(files: [FileCoverage(path: "Sources/Stale.swift", lines: [
            LineCoverage(line: 1, hits: 1, checksum: goLine)
        ])]).merging(CoverageData(files: [FileCoverage(path: "./Sources/Stale.swift", lines: [
            LineCoverage(line: 1, hits: 1, checksum: runLine)
        ])]))
        let merged = FlowCoverageReport(report: staleReport(), coverage: runs)
        XCTAssertEqual(merged.diagnostics.map(\.code), [.staleFile])
        XCTAssertEqual(merged.diagnostics.first?.message.contains("for line 2 "), true)
    }

    func testTheFirstFailingCheckNamesTheStaleness() throws {
        let otherText = FileCoverage.sourceDigest(of: "func stale() {}")
        let runLine = "LdjAbLrxMZB2pMbXOtihdQ"
        func message(_ lines: [LineCoverage], digest: String? = nil, revision: String? = nil) -> String? {
            let coverage = CoverageData(
                files: [FileCoverage(path: "Sources/Stale.swift", lines: lines, sourceDigest: digest)],
                revision: revision.map(RevisionIdentity.init)
            )
            let diagnostics = FlowCoverageReport(report: staleReport(), coverage: coverage).diagnostics
            XCTAssertLessThanOrEqual(diagnostics.count, 1, "One diagnostic per file")
            return diagnostics.first?.message
        }
        let pastTheEnd = [LineCoverage(line: 1, hits: 1, checksum: runLine), LineCoverage(line: 9, hits: 1)]
        let wrongLine = [LineCoverage(line: 1, hits: 1, checksum: runLine)]

        let all = try XCTUnwrap(message(pastTheEnd, digest: otherText, revision: "c0"))
        XCTAssertTrue(all.contains("records line 10, but the file has 3 lines"), all)
        let stamps = try XCTUnwrap(message(wrongLine, digest: otherText, revision: "c0"))
        XCTAssertTrue(stamps.contains("recorded at revision c0"), stamps)
        let digestAndLine = try XCTUnwrap(message(wrongLine, digest: otherText, revision: "target"))
        XCTAssertTrue(digestAndLine.contains("whose digest differs"), digestAndLine)
        let lineOnly = try XCTUnwrap(message(wrongLine, revision: "target"))
        XCTAssertTrue(lineOnly.contains("checksum for line 2"), lineOnly)
    }

    func testWithoutTargetTextOnlyTheRevisionIsChecked() {
        // Only the base side's text is known, as when the file comparison lacks a target snapshot.
        let base = SourceSnapshot(
            path: "Sources/Stale.swift",
            revision: RevisionIdentity("base"),
            language: .swift,
            text: "func stale() {\n    go()\n}"
        )
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [FileFlowDelta(
                comparison: FileComparison(old: base, new: nil),
                entityChanges: [],
                functionDeltas: [goFunction]
            )]
        )
        let file = FileCoverage(
            path: "Sources/Stale.swift",
            lines: [LineCoverage(line: 1, hits: 1, checksum: "LdjAbLrxMZB2pMbXOtihdQ")],
            sourceDigest: FileCoverage.sourceDigest(of: "func stale() {}")
        )
        let unchecked = FlowCoverageReport(report: report, coverage: CoverageData(files: [file]))
        XCTAssertEqual(unchecked.diagnostics, [])
        XCTAssertEqual(unchecked.functions.flatMap(\.nodes).map(\.status), [.covered])
        let elsewhere = FlowCoverageReport(report: report, coverage: CoverageData(files: [file], revision: .init("c0")))
        XCTAssertEqual(elsewhere.diagnostics.map(\.code), [.staleFile])
    }

    // MARK: Fixtures

    /// A report whose one change is `go()` on line 1 of `Sources/Stale.swift`, with `text` on both sides.
    private func staleReport(
        target: RevisionIdentity = RevisionIdentity("target"),
        text: String = "func stale() {\n    go()\n}"
    ) -> RevisionFlowDeltaReport {
        func snapshot(_ revision: RevisionIdentity) -> SourceSnapshot {
            SourceSnapshot(path: "Sources/Stale.swift", revision: revision, language: .swift, text: text)
        }
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: target,
            files: [FileFlowDelta(
                comparison: FileComparison(old: snapshot(RevisionIdentity("base")), new: snapshot(target)),
                entityChanges: [],
                functionDeltas: [goFunction]
            )]
        )
    }

    /// `stale()` in `Sources/Stale.swift`, which adds `go()` on line 1.
    private var goFunction: FunctionFlowDelta {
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
            path: "Sources/Stale.swift",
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
        return FunctionFlowDelta(
            id: StableID(rawValue: "function-stale"),
            entityChange: EntityChange(kind: .modified, old: entity, new: entity, confidence: nil),
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: [FlowNodeDelta(id: StableID(rawValue: "delta-go()"), old: nil, new: node, state: .added)],
            edges: []
        )
    }
}
