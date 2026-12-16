import FlowDeltaCore
import Foundation
import XCTest

/// Follow-ups to the coverage review of #87 and #88: parses stop in a cancelled task whatever the text holds, coverage
/// decodes as its initializers build it, merged runs keep their disagreements, every supported producer's line
/// checksums read as fresh, and a root with a directory decides where the paths under it live.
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
