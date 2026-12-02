import FlowDeltaCore
import XCTest

final class FunctionDeltaLookupTests: XCTestCase {
    private let range = SourceRange(
        start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0),
        end: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
    )

    private func entity(_ name: String, body: String = "") -> SourceEntity {
        SourceEntity(
            id: StableID(rawValue: name),
            kind: .function,
            name: name,
            qualifiedName: name,
            path: "A.swift",
            range: range,
            body: SyntaxNode(id: StableID(rawValue: "b.\(name)"), kind: "block", range: range, text: body)
        )
    }

    private func change(_ name: String, _ kind: EntityChangeKind = .modified, body: String = "") -> EntityChange {
        EntityChange(kind: kind, old: entity(name, body: body), new: entity(name, body: body), confidence: nil)
    }

    private func function(_ id: String, for change: EntityChange) -> FunctionFlowDelta {
        FunctionFlowDelta(
            id: StableID(rawValue: id),
            entityChange: change,
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: [],
            edges: []
        )
    }

    func testFindsTheDeltaOfAChange() {
        let first = change("a")
        let second = change("b")
        let lookup = FunctionDeltaLookup([function("f.a", for: first), function("f.b", for: second)])

        XCTAssertEqual(lookup.function(for: first)?.id.rawValue, "f.a")
        XCTAssertEqual(lookup.function(for: second)?.id.rawValue, "f.b")
        XCTAssertNil(lookup.function(for: change("c")))
        XCTAssertEqual(lookup.count, 2)
    }

    func testAChangeMustEqualTheDeltasChange() {
        let lookup = FunctionDeltaLookup([function("f.a", for: change("a", body: "old"))])

        // The same entity ID with a different kind or body is a different change.
        XCTAssertNil(lookup.function(for: change("a", .renamed, body: "old")))
        XCTAssertNil(lookup.function(for: change("a", body: "new")))
        XCTAssertEqual(lookup.function(forEntityID: StableID(rawValue: "a"))?.id.rawValue, "f.a")
    }

    func testFindsDeltasByIDAndKeepsTheFirstOfDuplicates() {
        let shared = change("a")
        let lookup = FunctionDeltaLookup([
            function("f.1", for: shared),
            function("f.2", for: shared),
            function("f.1", for: change("b"))
        ])

        XCTAssertEqual(lookup.function(for: shared)?.id.rawValue, "f.1")
        XCTAssertEqual(lookup.function(forEntityID: StableID(rawValue: "a"))?.id.rawValue, "f.1")
        XCTAssertEqual(lookup.function(withID: StableID(rawValue: "f.2"))?.entityChange, shared)
        XCTAssertEqual(lookup.function(withID: StableID(rawValue: "f.1"))?.entityChange, shared)
        XCTAssertNil(lookup.function(withID: StableID(rawValue: "f.3")))
    }

    func testReportLookupSpansEveryFile() {
        let first = change("a")
        let second = change("b")
        let snapshot = SourceSnapshot(path: "A.swift", revision: RevisionIdentity("r"), language: .swift, text: "")
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity("a"),
            target: RevisionIdentity("b"),
            files: [first, second].map { change in
                FileFlowDelta(
                    comparison: FileComparison(old: snapshot, new: snapshot),
                    entityChanges: [change],
                    functionDeltas: [function("f.\(change.entityID?.rawValue ?? "")", for: change)]
                )
            }
        )
        let lookup = FunctionDeltaLookup(report: report)

        XCTAssertEqual(lookup.function(for: second)?.id.rawValue, "f.b")
        XCTAssertEqual(lookup.function(withID: StableID(rawValue: "f.a"))?.entityChange, first)
    }
}
