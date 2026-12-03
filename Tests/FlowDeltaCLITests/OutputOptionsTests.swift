import ArgumentParser
@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class OutputOptionsTests: XCTestCase {
    func testAppendicesReachJSONAndMarkdownOutputs() throws {
        let options = try OutputOptions.parse(["--format", "json", "--emit", "markdown=report.md"])
        let report = try JSONDecoder().decode(
            FlowDeltaJSONDocument.self,
            from: Data(CommandRunnerTests.emptyReportJSON.utf8)
        ).report

        let outputs = try options.render(report, appendices: [StubAppendix(note: "hello")])

        XCTAssertEqual(outputs.map(\.destination), [.standardOutput, .file(path: "report.md")])
        let document = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(outputs[0].text.utf8))
        XCTAssertEqual(try document.appendices?["stub"]?.decode(StubAppendix.self), StubAppendix(note: "hello"))
        XCTAssertTrue(outputs[1].text.hasSuffix("\n## Stub appendix\n\n- note: hello\n"), outputs[1].text)
    }

    func testNoAppendicesKeepsTheOutputUnchanged() throws {
        let options = try OutputOptions.parse(["--format", "json"])
        let report = try JSONDecoder().decode(
            FlowDeltaJSONDocument.self,
            from: Data(CommandRunnerTests.emptyReportJSON.utf8)
        ).report
        let features = try AnalyzeFeatureOptions.parse([])
        let context = CommandHarness().context
        let outputs = try options.render(
            report,
            appendices: features.appendices(for: report, noise: options.noise, context: context)
        )
        XCTAssertEqual(outputs.map(\.text), try [FlowDeltaReportExporter().render(report, format: .json)])
    }
}

/// An appendix with one field, written under the key `stub`.
private struct StubAppendix: FlowDeltaExportAppendix, Codable, Equatable {
    let note: String

    var key: String {
        "stub"
    }

    var title: String {
        "Stub appendix"
    }

    func text() -> String {
        "note: \(note)"
    }

    func markdown() -> String {
        "- note: \(note)"
    }
}
