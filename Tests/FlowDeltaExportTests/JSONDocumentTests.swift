import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class JSONDocumentTests: XCTestCase {
    private let exporter = FlowDeltaReportExporter()

    func testBareReportDeclaresTheSchemaVersionAndStillDecodesAsAPlainReport() throws {
        let report = makeReport()
        let json = try exporter.render(report, format: .json)
        XCTAssertEqual(try exporter.json(report), json)

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertNotNil(object["files"], "The report's own keys stay at the top level")
        XCTAssertNil(object["report"])
        XCTAssertEqual(try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: Data(json.utf8)), report)

        let document = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document, FlowDeltaJSONDocument(report: report))
        XCTAssertEqual(document.schemaVersion, FlowDeltaJSONDocument.currentSchemaVersion)
        XCTAssertNil(document.walkthrough)
        XCTAssertEqual(try encode(document), json, "Round trip")
    }

    func testWalkthroughDocumentDeclaresTheSchemaVersionBesideReportAndWalkthrough() throws {
        let report = makeReport()
        let json = try exporter.render(report, format: .json, options: FlowDeltaExportOptions(includeWalkthrough: true))

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object.keys.sorted(), ["report", "schemaVersion", "walkthrough"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)

        let legacy = try JSONDecoder().decode(FlowDeltaExportDocument.self, from: Data(json.utf8))
        XCTAssertEqual(legacy.report, report)
        XCTAssertEqual(legacy.walkthrough.count, 1)

        let document = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertEqual(document.report, report)
        XCTAssertEqual(document.walkthrough, legacy.walkthrough)
        XCTAssertEqual(try encode(document), json, "Round trip")
    }

    func testJSONFromANewerSchemaIsRejectedInEitherShape() throws {
        let bare = try exporter.json(makeReport())
        let document = try exporter.render(
            makeReport(),
            format: .json,
            options: FlowDeltaExportOptions(includeWalkthrough: true)
        )
        for json in [bare, document] {
            let newer = json.replacingOccurrences(of: "\"schemaVersion\" : 1", with: "\"schemaVersion\" : 2")
            XCTAssertNotEqual(newer, json)
            XCTAssertThrowsError(try JSONDecoder().decode(
                FlowDeltaJSONDocument.self,
                from: Data(newer.utf8)
            )) { error in
                guard case let DecodingError.dataCorrupted(context) = error else {
                    return XCTFail("\(error)")
                }
                XCTAssertEqual(
                    context.debugDescription,
                    "The JSON declares schemaVersion 2, but this FlowDelta reads up to schemaVersion 1."
                )
                XCTAssertEqual(context.codingPath.map(\.stringValue), ["schemaVersion"])
            }
        }
    }

    func testJSONWrittenBeforeSchemaVersionsDecodesInEitherShape() throws {
        let report = makeReport()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bare = try encoder.encode(report)
        let bareText = try XCTUnwrap(String(bytes: bare, encoding: .utf8))
        XCTAssertFalse(bareText.contains("schemaVersion"))

        let document = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: bare)
        XCTAssertNil(document.schemaVersion)
        XCTAssertEqual(document.report, report)
        XCTAssertNil(document.walkthrough)

        let wrapped = "{\"report\":\(bareText),\"walkthrough\":[]}"
        let walkthroughDocument = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(wrapped.utf8))
        XCTAssertNil(walkthroughDocument.schemaVersion)
        XCTAssertEqual(walkthroughDocument.report, report)
        XCTAssertEqual(walkthroughDocument.walkthrough, [])

        let upgraded = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(encode(document).utf8))
        XCTAssertEqual(upgraded.schemaVersion, 1, "Writing always declares the current version")
    }

    private func encode(_ document: FlowDeltaJSONDocument) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try XCTUnwrap(String(bytes: encoder.encode(document), encoding: .utf8)) + "\n"
    }

    private func makeReport() -> RevisionFlowDeltaReport {
        let alpha = ExportFixture.change(.modified, "alpha")
        return ExportFixture.report(
            [alpha, ExportFixture.change(.unchanged, "gamma")],
            functions: [ExportFixture.function(alpha, nodes: [
                ExportFixture.node("total", .modified),
                ExportFixture.node("use", .affected, triggeredBy: "total")
            ])],
            concerns: [ExportFixture.concern(.behavioral, "alpha")]
        )
    }
}
