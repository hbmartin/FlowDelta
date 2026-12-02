import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class AffectedRangesTests: XCTestCase {
    private typealias Fixture = InteropFixture

    func testChangedScopeListsTargetLinesOfAddedAndModifiedNodes() {
        let ranges = AffectedRanges(report: makeReport(), scope: .changed)

        XCTAssertEqual(ranges.scope, .changed)
        XCTAssertEqual(ranges.base, "base")
        XCTAssertEqual(ranges.target, "target")
        XCTAssertEqual(ranges.files, [
            AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(5, 6), .init(11, 11)])
        ])
    }

    func testImpactScopeAddsAffectedNodes() {
        let ranges = AffectedRanges(report: makeReport(), scope: .impact)

        XCTAssertEqual(ranges.files, [
            AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(5, 6), .init(11, 11), .init(13, 13)])
        ])
    }

    func testFunctionsScopeListsWholeChangedFunctionsOnTheTargetSide() {
        let removed = Fixture.change(old: Fixture.entity("gone", path: "Sources/B.swift", lines: 1 ... 9), new: nil)
        let removedFunction = Fixture.function(removed, nodes: [Fixture.node("x", .removed, line: 2)])
        let added = Fixture.change(old: nil, new: Fixture.entity("fresh", path: "Sources/B.swift", lines: 30 ... 32))
        let addedFunction = Fixture.function(added, nodes: [Fixture.node("y", .added, line: 31)])
        let base = makeReport()
        let report = Fixture.report(
            base.entityChanges + [removed, added],
            functions: base.functionDeltas + [removedFunction, addedFunction]
        )

        XCTAssertEqual(AffectedRanges(report: report, scope: .functions).files, [
            AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(3, 20)]),
            AffectedRanges.File(path: "Sources/B.swift", ranges: [.init(31, 33)])
        ])
    }

    func testNoiseThePolicyHidesIsLeftOutOfEveryScope() {
        let change = Fixture.change(
            old: Fixture.entity("tidy", lines: 40 ... 50),
            new: Fixture.entity("tidy", lines: 40 ... 50)
        )
        let function = Fixture.function(change, nodes: [
            Fixture.node("spacing", .modified, line: 42, noise: .formatting),
            Fixture.node("after", .affected, line: 44, triggers: ["spacing"])
        ])
        let report = Fixture.report([change], functions: [function])

        for scope in AffectedRangeScope.allCases {
            XCTAssertEqual(AffectedRanges(report: report, scope: scope, noise: .hideFormatting).files, [], "\(scope)")
            XCTAssertFalse(AffectedRanges(report: report, scope: scope).files.isEmpty, "\(scope)")
        }
    }

    func testRangesAreOneBasedInclusiveSortedAndMerged() {
        let change = Fixture.change(
            old: Fixture.entity("f", lines: 0 ... 30),
            new: Fixture.entity("f", lines: 0 ... 30)
        )
        let spanning = FlowNodeDelta(
            id: StableID(rawValue: "spanning"),
            old: nil,
            new: FlowNode(
                id: StableID(rawValue: "new.spanning"),
                kind: .basicBlock,
                label: "spanning",
                sourceRanges: [
                    // Ends at the start of line 12, so it does not touch it.
                    SourceRange(
                        start: Fixture.location(line: 9, column: 0),
                        end: Fixture.location(line: 12, column: 0)
                    ),
                    Fixture.range(20, 21)
                ],
                sourceOrder: 1
            ),
            state: .added
        )
        let function = Fixture.function(change, nodes: [
            spanning,
            Fixture.node("inside", .modified, line: 10),
            Fixture.node("adjacent", .modified, line: 12),
            Fixture.node("apart", .added, line: 14),
            Fixture.node("overlap", .modified, line: 21)
        ])
        let ranges = AffectedRanges(report: Fixture.report([change], functions: [function]), scope: .changed)

        XCTAssertEqual(ranges.files.map(\.ranges), [[.init(10, 13), .init(15, 15), .init(21, 22)]])
    }

    func testFilesAreSortedByPathAndEmptyFilesAreLeftOut() {
        func modified(_ name: String, _ path: String, _ state: DeltaState) -> (EntityChange, FunctionFlowDelta) {
            let change = Fixture.change(
                old: Fixture.entity(name, path: path, lines: 0 ... 9),
                new: Fixture.entity(name, path: path, lines: 0 ... 9)
            )
            return (change, Fixture.function(change, nodes: [Fixture.node("\(name).s", state, line: 3)]))
        }
        let pairs = [
            modified("z", "z/Z.swift", .modified),
            modified("a", "a/A.swift", .added),
            modified("m", "m/M.swift", .retained)
        ]
        let report = Fixture.report(pairs.map(\.0), functions: pairs.map(\.1))

        XCTAssertEqual(AffectedRanges(report: report, scope: .changed).files.map(\.path), ["a/A.swift", "z/Z.swift"])
    }

    func testJSONHasTheDocumentedShapeAndRoundTrips() throws {
        let ranges = AffectedRanges(report: makeReport(), scope: .impact)
        let json = try ranges.json()

        XCTAssertTrue(json.hasSuffix("}\n"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object.keys.sorted(), ["base", "files", "schemaVersion", "scope", "target"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(object["scope"] as? String, "impact")
        let files = try XCTUnwrap(object["files"] as? [[String: Any]])
        XCTAssertEqual(files.first?["path"] as? String, "Sources/A.swift")
        XCTAssertEqual(files.first?["ranges"] as? [[Int]], [[5, 6], [11, 11], [13, 13]])
        XCTAssertEqual(try JSONDecoder().decode(AffectedRanges.self, from: Data(json.utf8)), ranges)
    }

    func testDecodingRejectsMalformedRanges() {
        for ranges in ["[[0, 2]]", "[[5, 4]]", "[[1]]"] {
            let json = """
            {"schemaVersion":1,"base":"b","target":"t","scope":"changed","files":[{"path":"A","ranges":\(ranges)}]}
            """
            XCTAssertThrowsError(try JSONDecoder().decode(AffectedRanges.self, from: Data(json.utf8)), ranges)
        }
    }

    func testMemberwiseInitializerSortsAndMerges() {
        let ranges = AffectedRanges(base: "b", target: "t", scope: .changed, files: [
            AffectedRanges.File(path: "b.swift", ranges: [.init(9, 9), .init(1, 3), .init(2, 5)]),
            AffectedRanges.File(path: "a.swift", ranges: []),
            AffectedRanges.File(path: "b.swift", ranges: [.init(6, 7)])
        ])

        XCTAssertEqual(ranges.files, [AffectedRanges.File(path: "b.swift", ranges: [.init(1, 7), .init(9, 9)])])
    }

    // MARK: Fixture

    /// `compute()` on lines 3–20 (1-based): an added statement on lines 5–6, a modified one on 11, an affected one on
    /// 13, a retained one on 15 and a removed one that was on base line 18.
    private func makeReport() -> RevisionFlowDeltaReport {
        let change = Fixture.change(
            old: Fixture.entity("compute", lines: 2 ... 19),
            new: Fixture.entity("compute", lines: 2 ... 19)
        )
        let added = FlowNodeDelta(
            id: StableID(rawValue: "added"),
            old: nil,
            new: FlowNode(
                id: StableID(rawValue: "new.added"),
                kind: .basicBlock,
                label: "let total = a",
                sourceRanges: [Fixture.range(4, 5)],
                sourceOrder: 4
            ),
            state: .added
        )
        let function = Fixture.function(change, nodes: [
            Fixture.node("entry", .retained, line: nil, kind: .entry),
            added,
            Fixture.node("modified", .modified, line: 10, oldLine: 8),
            Fixture.node("affected", .affected, line: 12, triggers: ["modified"]),
            Fixture.node("retained", .retained, line: 14),
            Fixture.node("removed", .removed, line: 17)
        ])
        return Fixture.report([change], functions: [function])
    }
}
