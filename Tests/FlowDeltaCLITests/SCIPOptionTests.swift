@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

/// `analyze --scip`: indexes of the target revision enrich the call graph, stale documents warn, and unreadable
/// indexes and misused options fail.
final class SCIPOptionTests: XCTestCase {
    func testAnIndexConfirmsCallsAndAStaleDocumentWarns() throws {
        let fixture = try goFixture()
        try Self.index(saveColumn: 5).write(to: fixture.directory.appending(path: "index.scip"))
        try Self.index(saveColumn: 6).write(to: fixture.directory.appending(path: "stale.scip"))

        let plain = try fixture.report(["HEAD~1"])
        XCTAssertEqual(resolutions(in: plain), ["Run -> Save: direct"])

        let enriched = fixture.run(["analyze", "--scip", "index.scip", "--format", "json", "HEAD~1"])
        XCTAssertEqual(enriched.status, 0, enriched.error)
        XCTAssertEqual(enriched.error, "")
        let report = try decode(FlowDeltaJSONDocument.self, from: enriched.output).report
        XCTAssertEqual(resolutions(in: report), ["Run -> Save: index"])

        let stale = fixture.run(["analyze", "--scip", "stale.scip", "--scip-root", ".", "--format", "json", "HEAD~1"])
        XCTAssertEqual(stale.status, 0, stale.error)
        XCTAssertEqual(stale.error, "warning: --scip skipped app.go: its text differs from the indexed text.\n")
        try XCTAssertEqual(resolutions(in: decode(FlowDeltaJSONDocument.self, from: stale.output).report), [
            "Run -> Save: direct"
        ])

        let nested = fixture.run([
            "analyze",
            "--scip",
            "index.scip",
            "--scip-root",
            "sub",
            "--format",
            "json",
            "HEAD~1"
        ])
        XCTAssertEqual(nested.status, 0, nested.error)
        // No document of the index lies below sub/.
        try XCTAssertEqual(
            resolutions(in: decode(FlowDeltaJSONDocument.self, from: nested.output).report),
            ["Run -> Save: direct"]
        )
    }

    func testADocumentInAnotherLanguageWarnsThatItIsUnsupported() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("function save() {}\nfunction run() {}\n", to: "app.ts")
        try fixture.commit("base")
        try fixture.write("function save() {}\nfunction run() { save(); }\n", to: "app.ts")
        try fixture.commit("target")
        let save = "scip-typescript npm app 1.0.0 `app.ts`/save()."
        let definition = Self.occurrence([0, 9, 13], save, definition: true)
        let document = Self.field(1, Array("app.ts".utf8)) + Self.field(2, definition)
        try Data(Self.field(2, document)).write(to: fixture.directory.appending(path: "index.scip"))

        let result = fixture.run(["analyze", "--scip", "index.scip", "--format", "json", "HEAD~1"])

        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(result.error, "warning: --scip skipped app.ts: only Go and Rust documents are read.\n")
        try XCTAssertEqual(resolutions(in: decode(FlowDeltaJSONDocument.self, from: result.output).report), [
            "run -> save: direct"
        ])
    }

    func testUnreadableIndexesExitWith1AndMisusedOptionsWith64() throws {
        let fixture = try goFixture()
        try Data([0x0B]).write(to: fixture.directory.appending(path: "bad.scip"))

        let missing = fixture.run(["analyze", "--scip", "missing.scip", "HEAD~1"])
        XCTAssertEqual(missing.status, 1)
        XCTAssertTrue(missing.error.hasPrefix("Error: Could not read the SCIP index missing.scip: "), missing.error)

        let malformed = fixture.run(["analyze", "--scip", "bad.scip", "HEAD~1"])
        XCTAssertEqual(malformed.status, 1)
        XCTAssertEqual(malformed.error, """
        Error: Could not read the SCIP index bad.scip: The SCIP index uses protobuf wire type 3, which SCIP never \
        writes.

        """)

        let summaryPath = fixture.directory.appending(path: "summary.json").path
        let saved = fixture.run([
            "analyze",
            "--format",
            "json",
            "--json-detail",
            "summary",
            "-o",
            summaryPath,
            "HEAD~1"
        ])
        XCTAssertEqual(saved.status, 0, saved.error)
        try Self.index(saveColumn: 5).write(to: fixture.directory.appending(path: "index.scip"))
        let fromSummary = fixture.run(["analyze", "--report", summaryPath, "--scip", "index.scip"])
        XCTAssertEqual(fromSummary.status, 1)
        XCTAssertTrue(fromSummary.error.contains("is a summary report"), fromSummary.error)

        let rootAlone = fixture.run(["analyze", "--scip-root", "sub", "HEAD~1"])
        XCTAssertEqual(rootAlone.status, 64, rootAlone.error)
        XCTAssertTrue(rootAlone.error.contains("--scip-root applies to --scip indexes"), rootAlone.error)
    }

    func testRustSameHeadAliasRejectsStaleModuleAndAcceptsItsCurrentTarget() throws {
        let fixture = try temporaryGitFixture()
        let lib = "crates/remote/src/lib.rs"
        let main = "app/src/main.rs"
        let old = "pub mod old_api { pub fn save() {} }"
        let new = "pub mod new_api { pub fn save() {} }"
        let call = "fn main() { remote::save(); }"
        try fixture.write(old + "\n" + new + "\n", to: lib)
        try fixture.write("use ::remote::old_api as remote;\n" + call + "\n", to: main)
        try fixture.commit("base")
        try fixture.write(old + "\n" + new.replacingOccurrences(of: "{}", with: "{ let _ = 1; }") + "\n", to: lib)
        try fixture.write("use ::remote::new_api as remote;\n" + call + "\n", to: main)
        try fixture.commit("target")

        let stale = "rust-analyzer cargo remote 1 lib/old_api/save()."
        let fresh = "rust-analyzer cargo remote 1 lib/new_api/save()."
        func document(_ path: String, _ occurrences: [[UInt8]]) -> [UInt8] {
            Self.field(2, Self.field(1, Array(path.utf8)) + occurrences.flatMap { Self.field(2, $0) })
        }
        let definitions = document(lib, [
            Self.occurrence([0, 25, 29], stale, definition: true),
            Self.occurrence([1, 25, 29], fresh, definition: true)
        ])
        for (symbol, expected) in [(stale, "direct"), (fresh, "index")] {
            let index = Data(definitions + document(main, [Self.occurrence([1, 20, 24], symbol, definition: false)]))
            try index.write(to: fixture.directory.appending(path: "alias.scip"))
            let result = fixture.run(["analyze", "--scip", "alias.scip", "--format", "json", "HEAD~1"])
            XCTAssertEqual(result.status, 0, result.error)
            let report = try decode(FlowDeltaJSONDocument.self, from: result.output).report
            let graph = try XCTUnwrap(report.callGraph)
            let names = Dictionary(graph.nodes.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            let targetEdges = graph.edges.filter { $0.state != .removed }
            XCTAssertEqual(targetEdges.map { names[$0.callee] }, ["new_api.save()"])
            XCTAssertEqual(targetEdges.map { $0.resolution?.rawValue }, [expected])
        }
    }

    // MARK: - Support

    /// A repository whose last commit makes `Run` call `Save`.
    private func goFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.write(Self.app(call: ""), to: "app.go")
        try fixture.commit("base")
        try fixture.write(Self.app(call: "\tSave()\n"), to: "app.go")
        try fixture.commit("target")
        return fixture
    }

    private static func app(call: String) -> String {
        "package app\n\nfunc Save() {}\n\nfunc Run() {\n\(call)}\n"
    }

    /// Each call edge as `caller -> callee: resolution`, sorted.
    private func resolutions(in report: RevisionFlowDeltaReport) -> [String] {
        guard let graph = report.callGraph else { return [] }
        let names = Dictionary(graph.nodes.map { ($0.id, $0.name.prefix { $0 != "(" }) }) { first, _ in first }
        return graph.edges.map { edge in
            "\(names[edge.caller] ?? "?") -> \(names[edge.callee] ?? "?"): \(edge.resolution?.rawValue ?? "-")"
        }.sorted()
    }

    /// A scip-go style index of the target `app.go`, its definition of `Save` at `saveColumn` of line 2.
    private static func index(saveColumn: Int) -> Data {
        let save = "scip-go gomod m v1 m/Save()."
        let run = "scip-go gomod m v1 m/Run()."
        let occurrences = [
            occurrence([2, saveColumn, saveColumn + 4], save, definition: true),
            occurrence([4, 5, 8], run, definition: true),
            occurrence([5, 1, 5], save, definition: false)
        ]
        let document = field(1, Array("app.go".utf8)) + occurrences
            .flatMap { field(2, $0) } + varint(6 << 3) + varint(1)
        return Data(field(2, document))
    }

    private static func occurrence(_ range: [Int], _ symbol: String, definition: Bool) -> [UInt8] {
        field(1, range.flatMap(varint)) + field(2, Array(symbol.utf8)) + (definition ? varint(3 << 3) + varint(1) : [])
    }

    private static func field(_ number: Int, _ bytes: [UInt8]) -> [UInt8] {
        varint(number << 3 | 2) + varint(bytes.count) + bytes
    }

    private static func varint(_ value: Int) -> [UInt8] {
        var remaining = value
        var bytes: [UInt8] = []
        repeat {
            let byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            bytes.append(remaining == 0 ? byte : byte | 0x80)
        } while remaining != 0
        return bytes
    }
}
