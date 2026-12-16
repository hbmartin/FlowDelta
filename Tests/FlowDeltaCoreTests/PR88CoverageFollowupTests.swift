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
}
