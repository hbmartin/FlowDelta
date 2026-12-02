import FlowDeltaCore
import FlowDeltaExport
import XCTest

final class GateTests: XCTestCase {
    private typealias Fixture = ExportFixture
    private let everything = FlowDeltaGate(conditions: Set(FlowDeltaGate.Condition.allCases))

    func testConditionsSpellTheirCommandLineNames() {
        XCTAssertEqual(
            FlowDeltaGate.Condition.allCases.map(\.rawValue),
            ["added", "removed", "modified", "affected", "behavioral", "tangled", "any"]
        )
    }

    func testUnchangedReportAndEmptyGateTripNothing() {
        let unchanged = Fixture.report([Fixture.change(.unchanged, "gamma")], concerns: [])
        XCTAssertEqual(everything.evaluate(unchanged, noise: .showAll), [])

        let added = Fixture.report([Fixture.change(.added, "alpha")])
        XCTAssertEqual(FlowDeltaGate(conditions: []).evaluate(added, noise: .showAll), [])
    }

    func testAddedAndRemovedFollowEntityChangesNotNodes() {
        let added = Fixture.report([Fixture.change(.added, "alpha")])
        XCTAssertEqual(everything.evaluate(added, noise: .showAll), [.added, .behavioral, .any])

        let removed = Fixture.report([Fixture.change(.removed, "alpha")])
        XCTAssertEqual(everything.evaluate(removed, noise: .showAll), [.removed, .behavioral, .any])

        let change = Fixture.change(.modified, "alpha")
        let addedNode = Fixture.report([change], functions: [Fixture.function(change, nodes: [
            Fixture.node("new", .added),
            Fixture.node("old", .removed)
        ])])
        XCTAssertEqual(everything.evaluate(addedNode, noise: .showAll), [.modified, .behavioral, .any])
    }

    func testModifiedIgnoresChangesTheNoisePolicyHides() {
        func report(_ noise: FlowNoiseLevel) -> RevisionFlowDeltaReport {
            let change = Fixture.change(.modified, "alpha")
            return Fixture.report([change], functions: [Fixture.function(change, nodes: [
                Fixture.node("statement", .modified, noise: noise)
            ])])
        }
        let gate = FlowDeltaGate(conditions: [.modified])
        let tripped = FlowNoiseLevel.allCases.map { level in
            FlowNoisePolicy.allCases.map { gate.evaluate(report(level), noise: $0) == [.modified] }
        }
        XCTAssertEqual(tripped, [
            [true, false, false], // formatting under show-all, hide-formatting, hide-cosmetic
            [true, true, false], // optional syntax
            [true, true, true] // rewrites are never hidden
        ])

        let declaration = Fixture.report([Fixture.change(.modified, "Model")])
        XCTAssertEqual(gate.evaluate(declaration, noise: .hideCosmetic), [.modified], "No function delta to hide")

        let signature = Fixture.change(.modified, "alpha")
        let unchangedBody = Fixture.report([signature], functions: [Fixture.function(signature, nodes: [
            Fixture.node("statement", .retained)
        ])])
        XCTAssertEqual(gate.evaluate(unchangedBody, noise: .hideCosmetic), [.modified], "A signature change is real")

        let moved = Fixture.report([Fixture.change(.moved, "alpha"), Fixture.change(.renamed, "beta")])
        XCTAssertEqual(gate.evaluate(moved, noise: .showAll), [], "Moves and renames are not modifications")
    }

    func testAffectedCountsOnlyNodesWhoseTriggersStillShow() {
        func report(_ noise: FlowNoiseLevel?) -> RevisionFlowDeltaReport {
            let change = Fixture.change(.modified, "alpha")
            return Fixture.report([change], functions: [Fixture.function(change, nodes: [
                Fixture.node("statement", .modified, noise: noise),
                Fixture.node("use", .affected, triggeredBy: "statement")
            ])])
        }
        let gate = FlowDeltaGate(conditions: [.affected])
        XCTAssertEqual(gate.evaluate(report(.formatting), noise: .showAll), [.affected])
        XCTAssertEqual(gate.evaluate(report(.formatting), noise: .hideFormatting), [], "Its only trigger is hidden")
        XCTAssertEqual(gate.evaluate(report(nil), noise: .hideCosmetic), [.affected])
    }

    func testBehavioralFollowsConcernsWhenTheReportHasThem() {
        let change = Fixture.change(.modified, "alpha")
        let function = Fixture.function(change, nodes: [Fixture.node("statement", .modified)])
        let gate = FlowDeltaGate(conditions: [.behavioral])
        func report(_ concerns: [FlowConcern]?) -> RevisionFlowDeltaReport {
            Fixture.report([change], functions: [function], concerns: concerns)
        }
        XCTAssertEqual(gate.evaluate(report([Fixture.concern(.behavioral, "alpha")]), noise: .showAll), [.behavioral])
        XCTAssertEqual(gate.evaluate(report([Fixture.concern(.refactoring, "alpha")]), noise: .showAll), [])
        XCTAssertEqual(gate.evaluate(report([]), noise: .showAll), [], "Grouped, and nothing behavioral")
        XCTAssertEqual(gate.evaluate(report(nil), noise: .showAll), [.behavioral], "Without concerns, nodes decide")
    }

    func testBehavioralWithoutConcernsNeedsANodeChangeThatIsNotNoise() {
        let gate = FlowDeltaGate(conditions: [.behavioral])
        func report(_ kind: EntityChangeKind, _ nodes: [FlowNodeDelta]) -> RevisionFlowDeltaReport {
            let change = Fixture.change(kind, "alpha")
            return Fixture.report([change], functions: [Fixture.function(change, nodes: nodes)])
        }
        let real = [Fixture.node("statement", .modified)]
        let noise = [Fixture.node("statement", .modified, noise: .rewrite)]
        let retained = [Fixture.node("statement", .retained)]
        XCTAssertEqual(gate.evaluate(report(.modified, real), noise: .showAll), [.behavioral])
        XCTAssertEqual(gate.evaluate(report(.renamed, real), noise: .showAll), [.behavioral], "A rename that changed")
        XCTAssertEqual(gate.evaluate(report(.modified, noise), noise: .showAll), [], "Noise is never behavioral")
        XCTAssertEqual(gate.evaluate(report(.modified, retained), noise: .showAll), [])
        XCTAssertEqual(gate.evaluate(report(.moved, retained), noise: .showAll), [])

        let reordered = report(.modified, noise)
        let function = reordered.functionDeltas[0]
        let edge = FlowEdge(source: StableID(rawValue: "a"), target: StableID(rawValue: "b"), kind: .fallthrough)
        let rewired = Fixture.report([function.entityChange], functions: [Fixture.function(
            function.entityChange,
            nodes: function.nodes,
            edges: [FlowEdgeDelta(id: StableID(rawValue: "edge"), old: nil, new: edge, state: .added)]
        )])
        XCTAssertEqual(gate.evaluate(rewired, noise: .showAll), [.behavioral], "Changed edges make noise real")
    }

    func testBehavioralWithoutConcernsCountsChangesOutsideAFunctionBody() {
        let gate = FlowDeltaGate(conditions: [.behavioral])
        let declaration = Fixture.report([Fixture.change(.modified, "Model")])
        XCTAssertEqual(gate.evaluate(declaration, noise: .hideCosmetic), [.behavioral], "No function delta to clear it")
        XCTAssertEqual(gate.evaluate(Fixture.report([Fixture.change(.moved, "Model")]), noise: .showAll), [])

        func report(
            _ kind: EntityChangeKind,
            old oldHeader: [String]?,
            new newHeader: [String]?
        ) -> RevisionFlowDeltaReport {
            let change = EntityChange(
                kind: kind,
                old: Fixture.entity("alpha", declarationHeader: oldHeader),
                new: Fixture.entity("alpha", declarationHeader: newHeader),
                confidence: nil
            )
            return Fixture.report([change], functions: [Fixture.function(change, nodes: [
                Fixture.node("statement", .retained)
            ])])
        }
        let plain = ["func", "(", "x", ")"]
        let defaulted = ["func", "(", "x", "=", "1", ")"]
        XCTAssertEqual(gate.evaluate(report(.modified, old: plain, new: defaulted), noise: .showAll), [.behavioral])
        XCTAssertEqual(gate.evaluate(report(.renamed, old: plain, new: defaulted), noise: .showAll), [.behavioral])
        XCTAssertEqual(gate.evaluate(report(.modified, old: plain, new: plain), noise: .showAll), [])
        XCTAssertEqual(
            gate.evaluate(report(.modified, old: nil, new: defaulted), noise: .showAll),
            [],
            "Unknown header"
        )
    }

    func testTangledNeedsTwoBehavioralConcerns() {
        let alpha = Fixture.change(.modified, "alpha")
        let beta = Fixture.change(.modified, "beta")
        let gate = FlowDeltaGate(conditions: [.tangled])
        let one = Fixture.report([alpha, beta], concerns: [Fixture.concern(.behavioral, "alpha", "beta")])
        XCTAssertEqual(gate.evaluate(one, noise: .showAll), [])
        let two = Fixture.report([alpha, beta], concerns: [
            Fixture.concern(.behavioral, "alpha"),
            Fixture.concern(.behavioral, "beta")
        ])
        XCTAssertEqual(gate.evaluate(two, noise: .showAll), [.tangled])
        XCTAssertEqual(everything.evaluate(two, noise: .showAll), [.modified, .behavioral, .tangled, .any])
    }

    func testAnyTripsForEveryOtherConditionAndResultsFollowAllCasesOrder() {
        let report = Fixture.report([Fixture.change(.added, "alpha")])
        XCTAssertEqual(FlowDeltaGate(conditions: [.any]).evaluate(report, noise: .showAll), [.any])
        XCTAssertEqual(FlowDeltaGate(conditions: [.any, .tangled, .added]).evaluate(report, noise: .showAll), [
            .added,
            .any
        ])

        let change = Fixture.change(.modified, "alpha")
        let formatting = Fixture.report([change], functions: [Fixture.function(change, nodes: [
            Fixture.node("statement", .modified, noise: .formatting)
        ])])
        XCTAssertEqual(FlowDeltaGate(conditions: [.any]).evaluate(formatting, noise: .showAll), [.any])
        XCTAssertEqual(FlowDeltaGate(conditions: [.any]).evaluate(formatting, noise: .hideFormatting), [])
    }
}
