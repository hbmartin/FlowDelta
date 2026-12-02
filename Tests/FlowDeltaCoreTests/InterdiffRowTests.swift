import FlowDeltaCore
import XCTest

/// Rows built from hand-made function deltas: the author's delta in each iteration, the comparison of the two
/// targets and, after a rebase, the comparison of the two bases.
final class InterdiffRowTests: XCTestCase {
    private typealias Fixture = InterdiffFixture

    private let base1 = Fixture.entity("total", revision: "base1")
    private let head1 = Fixture.entity("total", revision: "head1")
    private let base2 = Fixture.entity("total", revision: "base2")
    private let head2 = Fixture.entity("total", revision: "head2")

    // The base sets `x`; both iterations add `log()` after it. The new base sets `x` differently.
    private let b1x = Fixture.node("b1.x", label: "x = 1", line: 1)
    private let b2x = Fixture.node("b2.x", label: "x = 2", line: 1)
    private let h1x = Fixture.node("h1.x", label: "x = 1", line: 1)
    private let h2x = Fixture.node("h2.x", label: "x = 2", line: 1)
    private let h1log = Fixture.node("h1.log", label: "log()", line: 2)
    private let h2log = Fixture.node("h2.log", label: "log()", line: 2)

    private func sources(
        previous: [FlowNodeDelta],
        current: [FlowNodeDelta]
    ) -> (FlowInterdiffSource, FlowInterdiffSource) {
        (
            Fixture.source(Fixture.modified(base1, head1), nodes: previous),
            Fixture.source(Fixture.modified(base2, head2), nodes: current)
        )
    }

    func testIdenticalChangesOnTheSameBaseAreTheSame() {
        let (previous, current) = sources(
            previous: [Fixture.delta(b1x, h1x, .retained), Fixture.delta(nil, h1log, .added)],
            current: [Fixture.delta(b1x, h2x, .retained), Fixture.delta(nil, h2log, .added)]
        )
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(h1x, h2x, .retained), Fixture.delta(h1log, h2log, .modified, noise: .formatting)]
        )

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: nil,
            baseMoved: false,
            maximumNodes: 50
        )

        XCTAssertEqual(row.marker, .same)
        XCTAssertEqual(row.reasons, [])
        XCTAssertEqual(row.nodes, [])
        XCTAssertEqual(row.comparison, .flow)
        XCTAssertEqual(row.qualifiedName, "total()")
        XCTAssertEqual(row.previous?.kind, .modified)
        XCTAssertEqual(row.current?.functionID, current.function?.id)
    }

    func testAnAuthorEditBetweenIterationsDiffersAndIsNotRebased() throws {
        let edited = Fixture.node("h2.log", label: "log(x)", line: 2)
        let (previous, current) = sources(
            previous: [Fixture.delta(b1x, h1x, .retained), Fixture.delta(nil, h1log, .added)],
            current: [Fixture.delta(b1x, h2x, .retained), Fixture.delta(nil, edited, .added)]
        )
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(h1x, h2x, .retained), Fixture.delta(h1log, edited, .modified)]
        )

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: nil,
            baseMoved: false,
            maximumNodes: 50
        )

        XCTAssertEqual(row.marker, .differs)
        XCTAssertEqual(row.reasons, [.statements])
        let node = try XCTUnwrap(row.nodes.first)
        XCTAssertEqual(row.nodes.count, 1)
        XCTAssertEqual(node.change, .modified)
        XCTAssertEqual(node.previousLabel, "log()")
        XCTAssertEqual(node.currentLabel, "log(x)")
        XCTAssertEqual(node.previousLine, 2)
        XCTAssertEqual(node.currentLine, 2)
        XCTAssertFalse(node.rebased)
    }

    func testAStatementOnlyTheNewBaseChangedIsRebased() throws {
        let (previous, current) = sources(
            previous: [Fixture.delta(b1x, h1x, .retained), Fixture.delta(nil, h1log, .added)],
            current: [Fixture.delta(b2x, h2x, .retained), Fixture.delta(nil, h2log, .added)]
        )
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(h1x, h2x, .modified), Fixture.delta(h1log, h2log, .retained)]
        )
        let base = Fixture.function(Fixture.modified(base1, base2), nodes: [Fixture.delta(b1x, b2x, .modified)])

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: base,
            baseMoved: true,
            maximumNodes: 50
        )

        XCTAssertEqual(row.marker, .differs)
        XCTAssertEqual(row.reasons, [.statements, .baseMoved])
        let node = try XCTUnwrap(row.nodes.first)
        XCTAssertTrue(node.rebased)
        XCTAssertEqual(row.rebasedNodeCount, 1)
    }

    func testAStatementTheNewBaseAddedIsRebasedButOneTheAuthorAddedIsNot() {
        let b2y = Fixture.node("b2.y", label: "y = 0", line: 3)
        let h2y = Fixture.node("h2.y", label: "y = 0", line: 3)
        let h2z = Fixture.node("h2.z", label: "z()", line: 4)
        let (previous, current) = sources(
            previous: [Fixture.delta(b1x, h1x, .retained), Fixture.delta(nil, h1log, .added)],
            current: [
                Fixture.delta(b2x, h2x, .retained),
                Fixture.delta(nil, h2log, .added),
                Fixture.delta(b2y, h2y, .retained),
                Fixture.delta(nil, h2z, .added)
            ]
        )
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [
                Fixture.delta(h1x, h2x, .retained),
                Fixture.delta(h1log, h2log, .retained),
                Fixture.delta(nil, h2y, .added),
                Fixture.delta(nil, h2z, .added)
            ]
        )
        let base = Fixture.function(
            Fixture.modified(base1, base2),
            nodes: [Fixture.delta(b1x, b2x, .retained), Fixture.delta(nil, b2y, .added)]
        )

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: base,
            baseMoved: true,
            maximumNodes: 50
        )

        XCTAssertEqual(row.nodes.map(\.currentLabel), ["y = 0", "z()"])
        XCTAssertEqual(row.nodes.map(\.rebased), [true, false])
        XCTAssertEqual(row.nodes.map(\.change), [.added, .added])
    }

    func testAStatementTheAuthorEditedIsNotRebasedEvenWhenTheBaseChangedIt() {
        let edited = Fixture.node("h2.x", label: "x = 3", line: 1)
        let (previous, current) = sources(
            previous: [Fixture.delta(b1x, h1x, .retained)],
            current: [Fixture.delta(b2x, edited, .modified)]
        )
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(h1x, edited, .modified)]
        )
        let base = Fixture.function(Fixture.modified(base1, base2), nodes: [Fixture.delta(b1x, b2x, .modified)])

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: base,
            baseMoved: true,
            maximumNodes: 50
        )

        XCTAssertEqual(row.nodes.map(\.rebased), [false])
    }

    func testABaseMoveAloneDiffersWithoutStatements() {
        let (previous, current) = sources(previous: [], current: [])

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(nil),
            base: nil,
            baseMoved: true,
            maximumNodes: 50
        )

        XCTAssertEqual(row.marker, .differs)
        XCTAssertEqual(row.reasons, [.baseMoved])
    }

    func testRewiredEdgesBetweenUnchangedStatementsDifferInControlFlow() {
        let (previous, current) = sources(previous: [], current: [])
        let exit1 = Fixture.exit("h1.exit")
        let exit2 = Fixture.exit("h2.exit")
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [
                Fixture.delta(h1x, h2x, .retained),
                Fixture.delta(h1log, h2log, .retained),
                Fixture.delta(exit1, exit2, .retained)
            ],
            edges: [
                FlowEdgeDelta(id: StableID(rawValue: "e1"), old: Fixture.edge(h1x, h1log), new: nil, state: .removed),
                FlowEdgeDelta(id: StableID(rawValue: "e2"), old: nil, new: Fixture.edge(h2log, h2x), state: .added)
            ]
        )

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: nil,
            baseMoved: false,
            maximumNodes: 50
        )

        XCTAssertEqual(row.marker, .differs)
        XCTAssertEqual(row.reasons, [.controlFlow])
        XCTAssertEqual(row.nodes, [])
    }

    func testStructuralNodesAreNotListedAndLongListsAreCappedButCounted() {
        let (previous, current) = sources(previous: [], current: [])
        let added = (0 ..< 3).map { Fixture.node("h2.n\($0)", label: "n\($0)()", line: 10 - $0) }
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: added.map { Fixture.delta(nil, $0, .added) } + [Fixture.delta(nil, Fixture.exit("h2.exit"), .added)]
        )

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: nil,
            baseMoved: false,
            maximumNodes: 2
        )

        XCTAssertEqual(row.differingNodeCount, 3)
        XCTAssertEqual(row.nodes.map(\.currentLabel), ["n2()", "n1()"])
    }

    func testABodyComparisonDiffersOnlyByItsBodiesAndDeclaration() {
        let renamed = Fixture.entity("grandTotal", revision: "head2")
        let previous = Fixture.source(Fixture.modified(base1, head1))
        let current = Fixture.source(Fixture.modified(base2, renamed))

        let same = FlowInterdiffRow.paired(
            previous: previous,
            current: Fixture.source(Fixture.modified(base2, head2)),
            heads: .body(differ: false),
            base: nil,
            baseMoved: false,
            maximumNodes: 50
        )
        let differs = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .body(differ: true),
            base: nil,
            baseMoved: false,
            maximumNodes: 50
        )

        XCTAssertEqual(same.marker, .same)
        XCTAssertEqual(same.comparison, .body)
        XCTAssertEqual(differs.marker, .differs)
        XCTAssertEqual(differs.reasons, [.body, .declaration])
        XCTAssertEqual(differs.qualifiedName, "grandTotal()")
    }

    func testUnpairedChangesAreDroppedOrIntroduced() {
        let previous = Fixture.source(Fixture.modified(base1, head1))
        let current = Fixture.source(Fixture.modified(nil, Fixture.entity("audit", revision: "head2")))

        let dropped = FlowInterdiffRow.unpaired(previous, from: .previous)
        let introduced = FlowInterdiffRow.unpaired(current, from: .current)

        XCTAssertEqual(dropped.marker, .dropped)
        XCTAssertEqual(dropped.previous?.kind, .modified)
        XCTAssertNil(dropped.current)
        XCTAssertNil(dropped.comparison)
        XCTAssertEqual(introduced.marker, .introduced)
        XCTAssertEqual(introduced.current?.kind, .added)
        XCTAssertEqual(introduced.qualifiedName, "audit()")
        XCTAssertNotEqual(dropped.id, introduced.id)
    }

    // MARK: Review fixes

    /// FlowNoiseClassifier does not report rewrites yet, so no analysis produces this delta end to end.
    func testAnEquivalentRewriteByOneAuthorDiffersAndIsNeverABaseCandidate() throws {
        let base = Fixture.node("b.x", label: "x = x + 1", line: 1)
        let kept = Fixture.node("h1.x", label: "x = x + 1", line: 1)
        let rewritten = Fixture.node("h2.x", label: "x += 1", line: 1)
        let previous = Fixture.source(Fixture.modified(base1, head1), nodes: [Fixture.delta(base, kept, .retained)])
        let current = Fixture.source(
            Fixture.modified(base1, head2),
            nodes: [Fixture.delta(base, rewritten, .modified, noise: .rewrite)]
        )
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(kept, rewritten, .modified, noise: .rewrite)]
        )

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: nil,
            baseMoved: false,
            maximumNodes: 50
        )

        XCTAssertEqual(row.marker, .differs)
        XCTAssertEqual(row.reasons, [.statements])
        let node = try XCTUnwrap(row.nodes.first)
        XCTAssertEqual(node.previousLabel, "x = x + 1")
        XCTAssertEqual(node.currentLabel, "x += 1")
        XCTAssertFalse(node.rebased)
        XCTAssertFalse(FlowInterdiffRow.hasRebaseCandidates(iteration, previous: previous, current: current))
    }

    func testCosmeticNoiseByAnAuthorStillLeavesAStatementAsTheBaseHadIt() {
        let reformatted = Fixture.node("h2.x", label: "x = 2", line: 1)
        let (previous, current) = sources(
            previous: [Fixture.delta(b1x, h1x, .retained)],
            current: [Fixture.delta(b2x, reformatted, .modified, noise: .optionalSyntax)]
        )
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(h1x, reformatted, .modified)]
        )
        let base = Fixture.function(Fixture.modified(base1, base2), nodes: [Fixture.delta(b1x, b2x, .modified)])

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: base,
            baseMoved: true,
            maximumNodes: 50
        )

        XCTAssertEqual(row.nodes.map(\.rebased), [true])
        XCTAssertTrue(FlowInterdiffRow.hasRebaseCandidates(iteration, previous: previous, current: current))
    }

    func testOnlyStatementsBothAuthorsLeftAloneAreRebaseCandidates() {
        let edited = Fixture.node("h2.log", label: "log(x)", line: 2)
        let (previous, current) = sources(
            previous: [Fixture.delta(b1x, h1x, .retained), Fixture.delta(nil, h1log, .added)],
            current: [Fixture.delta(b2x, h2x, .retained), Fixture.delta(nil, edited, .added)]
        )
        let authorOnly = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(h1x, h2x, .retained), Fixture.delta(h1log, edited, .modified)]
        )
        let withBaseStatement = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(h1x, h2x, .modified), Fixture.delta(h1log, edited, .modified)]
        )

        XCTAssertFalse(FlowInterdiffRow.hasRebaseCandidates(authorOnly, previous: previous, current: current))
        XCTAssertTrue(FlowInterdiffRow.hasRebaseCandidates(withBaseStatement, previous: previous, current: current))
    }

    func testAFunctionInADifferentFileDiffersInLocation() {
        let moved = Fixture.entity("total", revision: "head2", path: "Sources/Other.swift")
        let previous = Fixture.source(Fixture.modified(base1, head1))
        let current = Fixture.source(Fixture.modified(base2, moved))

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(nil),
            base: nil,
            baseMoved: false,
            maximumNodes: 50
        )

        XCTAssertEqual(row.marker, .differs)
        XCTAssertEqual(row.reasons, [.location])
        XCTAssertEqual(row.path, "Sources/Other.swift")
        XCTAssertEqual(row.previous?.path, "Sources/Cart.swift")
    }

    /// Upstream renamed Cart.swift to Basket.swift; the new iteration, rebased onto it, removes the function.
    func testARowNamesTheNewBaseWhenTheNewIterationRemovesTheFunction() {
        let renamedBase = Fixture.entity("total", revision: "base2", path: "Sources/Basket.swift")
        let previous = Fixture.source(Fixture.modified(base1, head1))
        let current = Fixture.source(Fixture.modified(renamedBase, nil))

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .body(differ: true),
            base: nil,
            baseMoved: true,
            maximumNodes: 50
        )

        XCTAssertEqual(row.marker, .differs)
        XCTAssertEqual(row.path, "Sources/Basket.swift")
        XCTAssertEqual(row.previous?.path, "Sources/Cart.swift")
        XCTAssertEqual(row.qualifiedName, "total()")
    }

    func testTheRebasedCountCoversStatementsTheRowDoesNotList() {
        let b1y = Fixture.node("b1.y", label: "y = 1", line: 2)
        let b2y = Fixture.node("b2.y", label: "y = 2", line: 2)
        let h1y = Fixture.node("h1.y", label: "y = 1", line: 2)
        let h2y = Fixture.node("h2.y", label: "y = 2", line: 2)
        let (previous, current) = sources(
            previous: [Fixture.delta(b1x, h1x, .retained), Fixture.delta(b1y, h1y, .retained)],
            current: [Fixture.delta(b2x, h2x, .retained), Fixture.delta(b2y, h2y, .retained)]
        )
        let iteration = Fixture.function(
            Fixture.modified(head1, head2),
            nodes: [Fixture.delta(h1x, h2x, .modified), Fixture.delta(h1y, h2y, .modified)]
        )
        let base = Fixture.function(
            Fixture.modified(base1, base2),
            nodes: [Fixture.delta(b1x, b2x, .modified), Fixture.delta(b1y, b2y, .modified)]
        )

        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: .flow(iteration),
            base: base,
            baseMoved: true,
            maximumNodes: 1
        )

        XCTAssertEqual(row.nodes.count, 1)
        XCTAssertEqual(row.differingNodeCount, 2)
        XCTAssertEqual(row.rebasedNodeCount, 2)
    }
}
