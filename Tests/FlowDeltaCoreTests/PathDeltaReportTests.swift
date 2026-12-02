@testable import FlowDeltaCore
import XCTest

/// The report-level path document: every function delta, sorted, versioned and round-tripping through JSON.
final class PathDeltaReportTests: XCTestCase {
    private typealias Fixture = PathFixture

    private static let straight = Fixture.Graph(
        names: ["entry", "a", "exit", "error"],
        edges: [Fixture.edge("entry", "a", .fallthrough), Fixture.edge("a", "exit", .returnFlow)]
    )

    private func report() -> RevisionFlowDeltaReport {
        let changed = Fixture.function(old: Self.straight, new: Self.straight, modified: ["a"], name: "zeta()")
        let unchanged = Fixture.function(old: Self.straight, new: Self.straight, name: "alpha()")
        let added = Fixture.function(old: nil, new: Self.straight, name: "beta()")
        let snapshot = SourceSnapshot(
            path: "Sources/Checkout/Shipping.swift",
            revision: RevisionIdentity("head"),
            language: .swift,
            text: ""
        )
        let file = FileFlowDelta(
            comparison: FileComparison(old: snapshot, new: snapshot),
            entityChanges: [changed, unchanged, added].map(\.entityChange),
            functionDeltas: [changed, unchanged, added]
        )
        return RevisionFlowDeltaReport(base: RevisionIdentity("base"), target: RevisionIdentity("head"), files: [file])
    }

    func testReportCoversEveryFunctionSortedByID() {
        let paths = FlowPathDeltaReport(report: report())

        XCTAssertEqual(paths.schemaVersion, FlowPathDeltaReport.currentSchemaVersion)
        XCTAssertEqual(paths.schemaVersion, 1)
        XCTAssertEqual(paths.base, RevisionIdentity("base"))
        XCTAssertEqual(paths.target, RevisionIdentity("head"))
        XCTAssertEqual(paths.functions.map(\.displayName), ["alpha()", "beta()", "zeta()"])
        XCTAssertEqual(paths.functions.map(\.id), paths.functions.map(\.id).sorted())
        XCTAssertEqual(paths.functions.map { $0.paths.map(\.kind) }, [[], [.added], [.modified]])
        XCTAssertEqual(paths.functions.first?.path, "Sources/Checkout/Shipping.swift")
        XCTAssertTrue(paths.note.contains("syntax alone"))
    }

    func testReportPassesOptionsToEachFunction() {
        let paths = FlowPathDeltaReport(report: report(), options: FlowPathOptions(maximumPathChanges: 0))

        XCTAssertEqual(paths.functions.map(\.paths.count), [0, 0, 0])
        XCTAssertEqual(paths.functions.map(\.truncated), [false, true, true])
    }

    func testReportRoundTripsThroughJSON() throws {
        let paths = FlowPathDeltaReport(report: report())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let data = try encoder.encode(paths)
        let decoded = try JSONDecoder().decode(FlowPathDeltaReport.self, from: data)

        XCTAssertEqual(decoded, paths)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("\"schemaVersion\":1"))
        XCTAssertFalse(text.contains("oldTerminal"), "Absent optional fields are not written")
    }
}
