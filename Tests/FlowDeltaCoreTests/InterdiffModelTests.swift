import FlowDeltaCore
import XCTest

final class InterdiffModelTests: XCTestCase {
    private let previous = FlowInterdiffRange(base: RevisionIdentity("base1"), target: RevisionIdentity("head1"))
    private let current = FlowInterdiffRange(base: RevisionIdentity("base1"), target: RevisionIdentity("head2"))

    private func row(
        _ name: String,
        path: String = "Sources/Cart.swift",
        marker: FlowInterdiffMarker = .differs
    ) -> FlowInterdiffRow {
        FlowInterdiffRow(
            id: StableID(rawValue: "\(path).\(name).\(marker.rawValue)"),
            marker: marker,
            path: path,
            qualifiedName: name,
            previous: nil,
            current: nil,
            comparison: nil
        )
    }

    func testMarkersUseRangeDiffSymbols() {
        XCTAssertEqual(FlowInterdiffMarker.allCases.map(\.symbol), ["=", "!", "<", ">"])
    }

    func testRowsSortByPathThenQualifiedNameThenMarker() {
        let interdiff = FlowInterdiff(
            previous: previous,
            current: current,
            rows: [
                row("b()", path: "Sources/B.swift"),
                row("z()", marker: .introduced),
                row("z()", marker: .dropped),
                row("a()", marker: .same)
            ],
            unchangedCount: 1
        )

        XCTAssertEqual(interdiff.rows.map(\.qualifiedName), ["b()", "a()", "z()", "z()"])
        XCTAssertEqual(interdiff.rows.map(\.marker), [.differs, .same, .dropped, .introduced])
        XCTAssertEqual(interdiff.omittedUnchangedCount, 0)
    }

    func testOmittedUnchangedCountsSameRowsThatAreNotListed() {
        let interdiff = FlowInterdiff(previous: previous, current: current, rows: [row("a()")], unchangedCount: 3)

        XCTAssertEqual(interdiff.omittedUnchangedCount, 3)
        XCTAssertFalse(interdiff.isRebased)
    }

    func testDifferentBasesMakeARebasedInterdiff() {
        let rebased = FlowInterdiffRange(base: RevisionIdentity("base2"), target: RevisionIdentity("head2"))

        XCTAssertTrue(FlowInterdiff(previous: previous, current: rebased, rows: [], unchangedCount: 0).isRebased)
    }

    func testReasonsKeepDeclarationOrderWithoutDuplicates() {
        let row = FlowInterdiffRow(
            id: StableID(rawValue: "row"),
            marker: .differs,
            path: "a.swift",
            qualifiedName: "a()",
            previous: nil,
            current: nil,
            comparison: .flow,
            reasons: [.baseMoved, .statements, .baseMoved]
        )

        XCTAssertEqual(row.reasons, [.statements, .baseMoved])
    }

    func testDocumentRoundTripsThroughJSONWithItsSchemaVersion() throws {
        let node = FlowInterdiffNode(
            id: StableID(rawValue: "node"),
            change: .modified,
            kind: .basicBlock,
            previousLabel: "x = 1",
            currentLabel: "x = 2",
            previousLine: 3,
            currentLine: 4,
            rebased: true
        )
        let change = FlowInterdiffChange(
            kind: .modified,
            path: "a.swift",
            qualifiedName: "a()",
            functionID: StableID(rawValue: "f")
        )
        let interdiff = FlowInterdiff(
            previous: previous,
            current: current,
            rows: [FlowInterdiffRow(
                id: StableID(rawValue: "row"),
                marker: .differs,
                path: "a.swift",
                qualifiedName: "a()",
                previous: change,
                current: change,
                comparison: .flow,
                reasons: [.statements],
                nodes: [node],
                differingNodeCount: 3
            )],
            unchangedCount: 2,
            diagnostics: [AnalysisDiagnostic(severity: .warning, code: .resourceLimit, message: "m", path: "a.swift")]
        )

        let data = try JSONEncoder().encode(interdiff)
        let decoded = try JSONDecoder().decode(FlowInterdiff.self, from: data)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(decoded, interdiff)
        XCTAssertEqual(object["schemaVersion"] as? Int, FlowInterdiff.currentSchemaVersion)
        XCTAssertEqual(decoded.rows.first?.rebasedNodeCount, 1)
        XCTAssertEqual(decoded.rows.first?.differingNodeCount, 3)
    }

    func testDiagnosticsSortByPathThenMessage() {
        let interdiff = FlowInterdiff(
            previous: previous,
            current: current,
            rows: [],
            unchangedCount: 0,
            diagnostics: [
                AnalysisDiagnostic(severity: .warning, code: .resourceLimit, message: "b", path: "b.swift"),
                AnalysisDiagnostic(severity: .warning, code: .resourceLimit, message: "z", path: "a.swift"),
                AnalysisDiagnostic(severity: .warning, code: .resourceLimit, message: "c", path: "a.swift")
            ]
        )

        XCTAssertEqual(interdiff.diagnostics.map(\.message), ["c", "z", "b"])
    }
}
