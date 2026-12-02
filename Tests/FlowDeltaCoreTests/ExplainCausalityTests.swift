import FlowDeltaCore
import XCTest

/// A node's causes follow causality links back to the changes that trigger them, depth first in trigger order,
/// listing each trigger's own causes once, where it is nearest the node.
final class ExplainCausalityTests: XCTestCase {
    private typealias Node = ExplainFixture.Node

    private func deltaID(_ name: String, in function: String = "shippingTotal") -> StableID {
        ExplainFixture.deltaID(name, in: function)
    }

    /// A function `chain` whose edges run entry → each name in `order` → exit, so reading order is `order`.
    private func chain(_ nodes: [Node], order: [String]) -> FunctionFlowDelta {
        let names = ["entry"] + order + ["exit"]
        return ExplainFixture.function(
            "chain",
            qualifiedName: "chain()",
            name: "chain",
            nodes: nodes,
            edges: zip(names, names.dropFirst()).map { ExplainFixture.edge($0, $1) }
        )
    }

    private func explain(
        _ name: String,
        in function: FunctionFlowDelta,
        options: FlowExplainOptions = .default
    ) throws -> FlowNodeExplanation {
        let explainer = FlowExplainer(report: ExplainFixture.report([function]), options: options)
        let key = function.id.rawValue.replacingOccurrences(of: ".function", with: "")
        return try XCTUnwrap(explainer.explain(.node(id: deltaID(name, in: key))).node)
    }

    /// Each cause as `name (end)` or `name`, indented two spaces per level.
    private func outline(_ causes: [FlowExplainCause], in function: String, depth: Int = 0) -> [String] {
        causes.flatMap { cause -> [String] in
            let name = String(cause.nodeID.rawValue.dropFirst("\(function).d.".count))
            let line = String(repeating: "  ", count: depth) + name + (cause.end.map { " (\($0.rawValue))" } ?? "")
            return [line] + outline(cause.causes, in: function, depth: depth + 1)
        }
    }

    func testChainsFollowTriggersBackToChanges() throws {
        let node = try explain("ret", in: ExplainFixture.shippingTotal)

        XCTAssertEqual(outline(node.causes, in: "shippingTotal"), [
            "g (changed)",
            "fee",
            "  x",
            "    i (changed)"
        ])
        XCTAssertFalse(node.causesTruncated)
        let guardCause = try XCTUnwrap(node.causes.first)
        XCTAssertEqual(guardCause.label, "guard !items.isEmpty")
        XCTAssertEqual(guardCause.state, .added)
        XCTAssertEqual(guardCause.newLine, 1)
        XCTAssertNil(guardCause.oldLine)
        XCTAssertEqual(guardCause.links, [FlowExplainLink(
            basis: .control, mechanism: .controlContext, symbol: nil, explanation: "g affects ret."
        )])
        let fee = node.causes[1]
        XCTAssertEqual(fee.links.map(\.symbol), ["fee"])
        XCTAssertEqual(fee.links.map(\.mechanism), [.definitionChanged])
        XCTAssertEqual(fee.causes.first?.links.map(\.symbol), ["total"])
        XCTAssertEqual(fee.causes.first?.causes.first?.state, .modified)
    }

    func testCausesAreTheSameWhateverOrderTheLinksAreIn() throws {
        let forward = try explain("ret", in: ExplainFixture.shippingTotal())
        let reversed = try explain("ret", in: ExplainFixture.shippingTotal(reversedCauses: true))
        XCTAssertEqual(forward, reversed)
    }

    func testLinksToOneTriggerAreOneCause() throws {
        let function = chain([
            Node(name: "d", state: .modified),
            Node(name: "u", state: .affected, causes: [
                ExplainFixture.data("d", "b", .definitionChanged),
                ExplainFixture.control("d", .controlDependence),
                ExplainFixture.data("d", "a", .definitionChanged),
                ExplainFixture.data("d", "a", .definitionChanged)
            ])
        ], order: ["d", "u"])
        let node = try explain("u", in: function)

        XCTAssertEqual(outline(node.causes, in: "chain"), ["d (changed)"])
        XCTAssertEqual(node.causes.first?.links.map(\.basis), [.control, .data, .data])
        XCTAssertEqual(node.causes.first?.links.map(\.symbol), [nil, "a", "b"])
    }

    func testCycleEndsTheChainWhereItWouldLoop() throws {
        let function = chain([
            Node(name: "c", state: .modified),
            Node(name: "b", state: .affected, causes: [ExplainFixture.data("a", "v"), ExplainFixture.control("c")]),
            Node(name: "a", state: .affected, causes: [ExplainFixture.data("b", "w")])
        ], order: ["c", "b", "a"])
        let node = try explain("a", in: function)

        XCTAssertEqual(outline(node.causes, in: "chain"), ["b", "  c (changed)", "  a (cycle)"])
        XCTAssertFalse(node.causesTruncated)
    }

    func testDepthLimitTruncatesLongChains() throws {
        // n1 ← n2 ← … ← n10 ← n11, which changed.
        let names = (1 ... 11).map { "n\($0)" }
        let nodes = names.enumerated().map { index, name in
            index == names.count - 1
                ? Node(name: name, state: .modified)
                : Node(name: name, state: .affected, causes: [ExplainFixture.data(names[index + 1], "v")])
        }
        let function = chain(nodes, order: names.reversed())

        let limited = try explain("n1", in: function)
        XCTAssertEqual(outline(limited.causes, in: "chain").last, "              n9 (depthLimit)")
        XCTAssertEqual(outline(limited.causes, in: "chain").count, 8)
        XCTAssertTrue(limited.causesTruncated)

        let deep = try explain("n1", in: function, options: FlowExplainOptions(maximumDepth: 10))
        XCTAssertEqual(outline(deep.causes, in: "chain").last, String(repeating: "  ", count: 9) + "n11 (changed)")
        XCTAssertFalse(deep.causesTruncated)

        let none = try explain("n1", in: function, options: FlowExplainOptions(maximumDepth: 0))
        XCTAssertEqual(none.causes, [])
        XCTAssertTrue(none.causesTruncated)
    }

    func testSharedTriggersListTheirCausesOnce() throws {
        // r ← a ← c ← d and r ← b ← c.
        let function = chain([
            Node(name: "d", state: .modified),
            Node(name: "c", state: .affected, causes: [ExplainFixture.control("d")]),
            Node(name: "a", state: .affected, causes: [ExplainFixture.data("c", "x")]),
            Node(name: "b", state: .affected, causes: [ExplainFixture.data("c", "y")]),
            Node(name: "r", state: .affected, causes: [ExplainFixture.data("b", "q"), ExplainFixture.data("a", "p")])
        ], order: ["d", "c", "a", "b", "r"])
        let node = try explain("r", in: function)

        XCTAssertEqual(outline(node.causes, in: "chain"), ["a", "  c", "    d (changed)", "b", "  c (repeated)"])
    }

    func testTriggersAreExpandedWhereTheyAreNearestTheNode() throws {
        // r ← a ← c and r ← c directly: c's causes belong under r, not under a.
        let function = chain([
            Node(name: "d", state: .modified),
            Node(name: "a", state: .affected, causes: [ExplainFixture.data("c", "x")]),
            Node(name: "c", state: .affected, causes: [ExplainFixture.control("d")]),
            Node(name: "r", state: .affected, causes: [ExplainFixture.data("c", "y"), ExplainFixture.data("a", "p")])
        ], order: ["d", "a", "c", "r"])
        let node = try explain("r", in: function)

        XCTAssertEqual(outline(node.causes, in: "chain"), ["a", "  c (repeated)", "c", "  d (changed)"])
    }

    func testUnchangedAndMissingTriggersEndTheirChains() throws {
        let function = chain([
            Node(name: "u", state: .retained),
            Node(name: "y", state: .affected, causes: [
                ExplainFixture.data("u", "v", .dependencyAdded), ExplainFixture.data("ghost", "w")
            ])
        ], order: ["u", "y"])
        let node = try explain("y", in: function)

        XCTAssertEqual(outline(node.causes, in: "chain"), ["u (unchanged)", "ghost (missing)"])
        let ghost = try XCTUnwrap(node.causes.last)
        XCTAssertNil(ghost.label)
        XCTAssertNil(ghost.state)
    }

    func testAChangedNodeHasNoCausesButNamesWhatItAffects() throws {
        let explainer = FlowExplainer(report: ExplainFixture.report())
        let condition = try XCTUnwrap(explainer.explain(.node(id: deltaID("i"))).node)
        XCTAssertEqual(condition.causes, [])
        XCTAssertEqual(condition.affectedNodes.map(\.id), [deltaID("x")])

        let guardNode = try XCTUnwrap(explainer.explain(.node(id: deltaID("g"))).node)
        XCTAssertEqual(guardNode.affectedNodes.map(\.id), [deltaID("ret")])
    }
}
