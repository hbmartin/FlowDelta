@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

/// What one in-process run of `flowdelta` returned and wrote.
struct CommandResult {
    let status: Int32
    let output: String
    let error: String
}

extension GitFixture {
    /// Runs `flowdelta` with `arguments` in the fixture.
    func run(_ arguments: [String]) -> CommandResult {
        let harness = harness()
        let status = harness.run(arguments)
        return CommandResult(status: status, output: harness.standardOutput.text, error: harness.standardError.text)
    }

    /// The report `flowdelta analyze --format json` writes for `revisions`.
    func report(_ revisions: [String]) throws -> RevisionFlowDeltaReport {
        let result = run(["analyze", "--format", "json"] + revisions)
        XCTAssertEqual(result.status, 0, result.error)
        return try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(result.output.utf8)).report
    }

    /// Saves the JSON report of `revisions` to `name` in the fixture and returns its path.
    func saveReport(_ revisions: [String], as name: String) throws -> String {
        let path = directory.appending(path: name).path
        let result = run(["analyze", "--format", "json", "-o", path] + revisions)
        XCTAssertEqual(result.status, 0, result.error)
        return path
    }
}

/// Runs `flowdelta` with `arguments` outside any repository and with an empty environment, as a run that only reads
/// saved files does.
func runWithoutGit(_ arguments: [String], in directory: URL) -> CommandResult {
    let harness = CommandHarness(environment: [:], directory: directory)
    let status = harness.run(arguments)
    return CommandResult(status: status, output: harness.standardOutput.text, error: harness.standardError.text)
}

/// A Swift file with more syntax nodes than the analysis parses, so analyzing it records an error.
let unanalyzableSwiftFile = "func big() -> Int {\n    var total = 0\n"
    + String(repeating: "    total += 1\n", count: 20000)
    + "    return total\n}\n"

/// Decodes `text` as JSON of `type`.
func decode<Document: Decodable>(_: Document.Type, from text: String) throws -> Document {
    try JSONDecoder().decode(Document.self, from: Data(text.utf8))
}
