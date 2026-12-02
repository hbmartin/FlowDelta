import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class AppendixTests: XCTestCase {
    private let exporter = FlowDeltaReportExporter()

    func testNoAppendicesLeaveEveryFormatUnchanged() throws {
        let report = makeReport()
        for options in [FlowDeltaExportOptions.default, FlowDeltaExportOptions(includeWalkthrough: true)] {
            for format in FlowDeltaExportFormat.allCases {
                XCTAssertEqual(
                    try exporter.render(report, format: format, options: options, appendices: []),
                    try exporter.render(report, format: format, options: options),
                    format.rawValue
                )
            }
        }
    }

    func testBareJSONWritesAppendicesByKeyBesideTheSchemaVersion() throws {
        let report = makeReport()
        let json = try exporter.render(report, format: .json, options: .default, appendices: [coverage, notes])

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertNotNil(object["files"], "The report's own keys stay at the top level")
        let appendices = try XCTUnwrap(object["appendices"] as? [String: Any])
        XCTAssertEqual(appendices.keys.sorted(), ["coverage", "notes"])
        XCTAssertEqual((appendices["coverage"] as? [String: Any])?["untested"] as? Int, 2)
        XCTAssertEqual(appendices["notes"] as? [String], ["first", "second"])
        XCTAssertEqual(try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: Data(json.utf8)), report)

        let document = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.report, report)
        XCTAssertNil(document.walkthrough)
        XCTAssertEqual(try document.appendices?["coverage"]?.decode(CoverageAppendix.self), coverage)
        XCTAssertEqual(try encode(document), json, "Round trip")
    }

    func testWalkthroughJSONWritesAppendicesBesideReportAndWalkthrough() throws {
        let json = try exporter.render(
            makeReport(),
            format: .json,
            options: FlowDeltaExportOptions(includeWalkthrough: true),
            appendices: [coverage]
        )

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object.keys.sorted(), ["appendices", "report", "schemaVersion", "walkthrough"])
        let document = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.appendices?.keys.sorted(), ["coverage"])
        XCTAssertNotNil(document.walkthrough)
        XCTAssertEqual(try encode(document), json, "Round trip")
    }

    func testJSONWithoutAppendicesDecodesWithNone() throws {
        let report = makeReport()
        for options in [FlowDeltaExportOptions.default, FlowDeltaExportOptions(includeWalkthrough: true)] {
            let json = try exporter.render(report, format: .json, options: options)
            XCTAssertFalse(json.contains("appendices"))
            XCTAssertNil(try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(json.utf8)).appendices)
        }
        let empty = FlowDeltaJSONDocument(report: report, walkthrough: nil, appendices: [:])
        XCTAssertNil(empty.appendices, "An empty set of appendices is stored as none")
        XCTAssertEqual(empty, FlowDeltaJSONDocument(report: report))
    }

    func testTableAppendsEachAppendixUnderItsTitleInOrderAndEscapesControlCharacters() throws {
        let report = makeReport()
        let plain = try exporter.render(report, format: .table)
        let value = try exporter.render(report, format: .table, options: .default, appendices: [notes, coverage])

        XCTAssertTrue(value.hasPrefix(plain))
        XCTAssertEqual(
            String(value.dropFirst(plain.count)),
            "\nNotes\n-----\n- first\n- second \\u{1B}[2J\n\nCoverage gaps\n-------------\n2 changed nodes untested\n"
        )
    }

    func testTableSplitsTextOnEveryLineBreakAndKeepsBlankLines() throws {
        let report = makeReport()
        let plain = try exporter.render(report, format: .table)
        let raw = RawAppendix(body: "one\r\ntwo\r\n\r\nthree\rfour\u{2028}five\u{85}\n\tsix\r\n")
        let value = try exporter.render(report, format: .table, options: .default, appendices: [raw])

        XCTAssertEqual(
            String(value.dropFirst(plain.count)),
            "\nRaw\n---\none\ntwo\n\nthree\nfour\nfive\n\n\\u{9}six\n"
        )
    }

    func testMarkdownAppendsEachAppendixAsASection() throws {
        let report = makeReport()
        let plain = try exporter.render(report, format: .markdown)
        let value = try exporter.render(report, format: .markdown, options: .default, appendices: [coverage, notes])

        XCTAssertTrue(value.hasPrefix(plain))
        XCTAssertEqual(
            String(value.dropFirst(plain.count)),
            "\n## Coverage gaps\n\n**2** changed nodes untested.\n\n## Notes\n\n- `first`\n- `second`\n"
        )
    }

    func testMermaidLeavesAppendicesOut() throws {
        let report = makeReport()
        XCTAssertEqual(
            try exporter.render(report, format: .mermaid, options: .default, appendices: [coverage]),
            try exporter.render(report, format: .mermaid)
        )
    }

    func testEmptyAndDuplicateKeysAreRejectedInEveryFormat() {
        for format in FlowDeltaExportFormat.allCases {
            XCTAssertThrowsError(
                try exporter.render(makeReport(), format: format, options: .default, appendices: [coverage, coverage])
            ) { error in
                XCTAssertEqual(error as? FlowDeltaExportAppendixError, .duplicateKey("coverage"))
            }
            XCTAssertThrowsError(try exporter.render(
                makeReport(),
                format: format,
                options: .default,
                appendices: [NotesAppendix(key: "", lines: [])]
            )) { error in
                XCTAssertEqual(error as? FlowDeltaExportAppendixError, .emptyKey)
            }
        }
    }

    func testJSONValueRoundTripsEveryShape() throws {
        let json = """
        {"a":null,"b":true,"c":false,"d":0,"e":-12,"f":1.5,"g":"text","h":[1,"two",[]],"i":{"nested":{}}}
        """
        let value = try JSONDecoder().decode(FlowDeltaJSONValue.self, from: Data(json.utf8))
        XCTAssertEqual(value, .object([
            "a": .null,
            "b": .bool(true),
            "c": .bool(false),
            "d": .integer(0),
            "e": .integer(-12),
            "f": .number(1.5),
            "g": .string("text"),
            "h": .array([.integer(1), .string("two"), .array([])]),
            "i": .object(["nested": .object([:])])
        ]))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try JSONDecoder().decode(FlowDeltaJSONValue.self, from: encoder.encode(value)), value)
        XCTAssertEqual(try FlowDeltaJSONValue(encoding: coverage).decode(CoverageAppendix.self), coverage)
    }

    /// JSON has one number type and `JSONDecoder` does not expose a number's literal, so a value is an integer when
    /// it is whole and fits in `Int`, however it was written; pins the limit ``FlowDeltaJSONValue`` documents.
    func testJSONValueNumbersFollowTheirValueNotTheirLiteral() throws {
        func decode(_ json: String) throws -> FlowDeltaJSONValue {
            try JSONDecoder().decode(FlowDeltaJSONValue.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode("1.0"), .integer(1))
        XCTAssertEqual(try decode("1e3"), .integer(1000))
        XCTAssertEqual(try decode("9007199254740993"), .integer(9_007_199_254_740_993), "Exact within Int")
        XCTAssertEqual(try decode("2.5e-1"), .number(0.25))

        XCTAssertEqual(try String(bytes: JSONEncoder().encode(FlowDeltaJSONValue.number(2)), encoding: .utf8), "2")
        XCTAssertEqual(try FlowDeltaJSONValue(encoding: FlowDeltaJSONValue.number(2)), .integer(2))
        XCTAssertEqual(try FlowDeltaJSONValue(encoding: 2.0), .integer(2))
        XCTAssertEqual(try FlowDeltaJSONValue(encoding: 1e300), .number(1e300))

        XCTAssertEqual(try decode("9223372036854775807"), .integer(.max))
        XCTAssertEqual(try decode("9223372036854775808"), .number(9_223_372_036_854_775_808))
        XCTAssertEqual(
            try decode("18446744073709551617"),
            .number(18_446_744_073_709_551_616),
            "Beyond Int a number is a Double, which keeps 53 bits"
        )
        XCTAssertEqual(try FlowDeltaJSONValue(encoding: UInt64.max), .number(18_446_744_073_709_551_616))
    }

    // MARK: Fixture

    private let coverage = CoverageAppendix(untested: 2, paths: ["A.swift"])
    private let notes = NotesAppendix(key: "notes", lines: ["first", "second \u{1B}[2J"])

    private func makeReport() -> RevisionFlowDeltaReport {
        let alpha = ExportFixture.change(.modified, "alpha")
        return ExportFixture.report(
            [alpha],
            functions: [ExportFixture.function(alpha, nodes: [
                ExportFixture.node("total", .modified),
                ExportFixture.node("use", .affected, triggeredBy: "total")
            ])]
        )
    }

    private func encode(_ document: FlowDeltaJSONDocument) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try XCTUnwrap(String(bytes: encoder.encode(document), encoding: .utf8)) + "\n"
    }
}

/// An appendix whose JSON is its own encoding.
private struct CoverageAppendix: FlowDeltaExportAppendix, Codable, Equatable {
    let untested: Int
    let paths: [String]

    var key: String {
        "coverage"
    }

    var title: String {
        "Coverage gaps"
    }

    func text() -> String {
        "\(untested) changed nodes untested\n"
    }

    func markdown() -> String {
        "**\(untested)** changed nodes untested.\n\n"
    }
}

/// An appendix that writes its own JSON.
private struct NotesAppendix: FlowDeltaExportAppendix {
    let key: String
    let lines: [String]

    var title: String {
        "Notes"
    }

    func json() throws -> FlowDeltaJSONValue {
        .array(lines.map { .string(String($0.prefix { $0 != " " })) })
    }

    func text() -> String {
        lines.map { "- \($0)" }.joined(separator: "\n")
    }

    func markdown() -> String {
        lines.map { "- `\($0.prefix { $0 != " " })`" }.joined(separator: "\n")
    }
}

/// An appendix whose text is given as is.
private struct RawAppendix: FlowDeltaExportAppendix {
    let body: String

    var key: String {
        "raw"
    }

    var title: String {
        "Raw"
    }

    func json() throws -> FlowDeltaJSONValue {
        .string(body)
    }

    func text() -> String {
        body
    }

    func markdown() -> String {
        body
    }
}
