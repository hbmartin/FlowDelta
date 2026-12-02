@testable import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

/// Control causality stays near-linear on a large function: every walk is bounded by the graph, and a statement is
/// blamed only on the changes that explain it.
final class CausalityPerformanceTests: XCTestCase {
    /// A ladder of `if` blocks: every third condition changes, and every other block gains an early return.
    func testTwoThousandNodeCausalityIsFastAndLocal() {
        let old = Self.ladder(blocks: 660, isNew: false)
        let new = Self.ladder(blocks: 660, isNew: true)
        XCTAssertGreaterThanOrEqual(new.nodes.count, 2000)
        let pairs = Self.pairs(old, new)

        let start = Date()
        let nodes = Self.nodeDeltas(pairs, old, new)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 5, "causality for \(new.nodes.count) nodes took \(elapsed) s")
        let affected = nodes.filter { $0.state == .affected }
        XCTAssertFalse(affected.isEmpty)
        // A statement after an early return depends on its own block's condition, and on nothing further away.
        XCTAssertLessThanOrEqual(affected.map(\.causality.count).max() ?? 0, 2)
    }

    /// A 300-case reducer that gains one `return`: every statement after the switch gains a controller on 299 edges.
    func testWideSwitchContextIsLinearInTheSwitch() throws {
        func reducer(returning: Bool) -> String {
            let cases = (0 ..< 300).map { value in
                let early = returning && value == 150 ? "\n        return next" : ""
                return "    case \(value):\n        next = state + \(value)\(early)\n"
            }
            return "func reduce(state: Int, action: Int) -> Int {\n    var next = state\n    switch action {\n"
                + cases.joined() + "    default:\n        next = state\n    }\n    log(next)\n    return next\n}\n"
        }
        let limits = AnalysisLimits(maximumFlowNodesPerFunction: 2000, maximumFlowEdgesPerFunction: 4000)
        let start = Date()
        let function = try CausalityProbe.function(
            reducer(returning: false),
            reducer(returning: true),
            limits: limits
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertGreaterThan(function.nodes.count, 600)
        XCTAssertLessThan(elapsed, 30, "a 300-case switch took \(elapsed) s")
        let log = try CausalityProbe.node("log(next)", in: function)
        XCTAssertEqual(log.causality.filter { $0.mechanism == .controlContext }.count, 1)
        XCTAssertEqual(CausalityProbe.triggers(of: log, in: function).filter { $0 == "return next" }.count, 1)
    }

    func testCausalityDoesNotDependOnPairOrder() {
        let old = Self.ladder(blocks: 60, isNew: false)
        let new = Self.ladder(blocks: 60, isNew: true)
        let pairs = Self.pairs(old, new)
        var generator = SplitMix64(seed: 0xCA05_A11D)

        let expected = Self.nodeDeltas(pairs, old, new).sorted { $0.id < $1.id }
        for _ in 0 ..< 4 {
            let shuffled = Self.nodeDeltas(pairs.shuffled(using: &generator), old, new).sorted { $0.id < $1.id }
            XCTAssertEqual(shuffled, expected)
        }
        XCTAssertTrue(expected.contains { $0.causality.contains { $0.mechanism == .controlContext } })
        XCTAssertTrue(expected.contains { $0.causality.contains { $0.mechanism == .controlDependence } })
    }

    /// Each old ladder node paired with the new node of the same name.
    static func pairs(_ old: ControlFlowGraph, _ new: ControlFlowGraph) -> [NodePair] {
        old.nodes.compactMap { node in
            let partner = new.node(id: StableID(rawValue: node.id.rawValue.replacingOccurrences(
                of: "old:",
                with: "new:"
            )))
            return partner.map { NodePair(old: node, new: $0, confidence: MatchConfidence(tier: .gumTree, score: 1)) }
        }
    }

    /// The node deltas, with control causality, of `pairs` between two ladders.
    static func nodeDeltas(_ pairs: [NodePair], _ old: ControlFlowGraph, _ new: ControlFlowGraph) -> [FlowNodeDelta] {
        let entity = SourceEntity(
            id: StableID(rawValue: "entity"),
            kind: .function,
            name: "ladder",
            qualifiedName: "ladder",
            path: "ladder.txt",
            range: ZeroRange.value,
            body: SyntaxNode(id: StableID(rawValue: "body"), kind: "body", range: ZeroRange.value, text: "")
        )
        let noise = FlowNoiseClassifier(entityChange: EntityChange(
            kind: .modified,
            old: entity,
            new: entity,
            confidence: MatchConfidence(tier: .exactName, score: 1)
        ))
        return MatchedFlowDeltaBuilder().buildNodeDeltas(
            pairs: pairs,
            oldGraph: old,
            newGraph: new,
            noise: noise,
            analyses: DeltaGraphAnalyses(oldGraph: old, newGraph: new)
        )
    }

    /// Blocks of `if c { b; (return) }; s`, with conditions `c` changed in every third block on the new side and a
    /// return added to every other block.
    static func ladder(blocks: Int, isNew: Bool) -> ControlFlowGraph {
        let side = isNew ? "new" : "old"
        func id(_ name: String) -> StableID {
            StableID(rawValue: "\(side):\(name)")
        }
        var nodes = [
            FlowNode(id: id("entry"), kind: .entry, label: "entry", sourceOrder: -1),
            FlowNode(id: id("exit"), kind: .exit, label: "exit", sourceOrder: Int.max - 1),
            FlowNode(id: id("error"), kind: .errorExit, label: "error", sourceOrder: Int.max)
        ]
        var edges: [FlowEdge] = []
        var previous = id("entry")
        for block in 0 ..< blocks {
            let changes = isNew && block.isMultiple(of: 3)
            let returns = isNew && !block.isMultiple(of: 2)
            let condition = id("c\(block)")
            let body = id("b\(block)")
            let after = id("s\(block)")
            nodes += [
                FlowNode(
                    id: condition,
                    kind: .condition,
                    label: "if c\(block)\(changes ? "'" : "")",
                    sourceOrder: block * 4
                ),
                FlowNode(id: body, kind: .basicBlock, label: "b\(block)()", sourceOrder: block * 4 + 1),
                FlowNode(id: after, kind: .basicBlock, label: "s\(block)()", sourceOrder: block * 4 + 3)
            ]
            edges += [
                FlowEdge(source: previous, target: condition, kind: .fallthrough),
                FlowEdge(source: condition, target: body, kind: .conditionTrue),
                FlowEdge(source: condition, target: after, kind: .conditionFalse)
            ]
            if returns {
                let early = id("r\(block)")
                nodes.append(FlowNode(
                    id: early,
                    kind: .basicBlock,
                    label: "return \(block)",
                    sourceOrder: block * 4 + 2
                ))
                edges += [
                    FlowEdge(source: body, target: early, kind: .fallthrough),
                    FlowEdge(source: early, target: id("exit"), kind: .returnFlow)
                ]
            } else {
                edges.append(FlowEdge(source: body, target: after, kind: .fallthrough))
            }
            previous = after
        }
        edges.append(FlowEdge(source: previous, target: id("exit"), kind: .fallthrough))
        return ControlFlowGraph(
            entityID: StableID(rawValue: "entity"),
            nodes: nodes,
            edges: edges,
            entryID: id("entry"),
            exitID: id("exit"),
            errorExitID: id("error")
        )
    }
}

private enum ZeroRange {
    static let value = SourceRange(
        start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0),
        end: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
    )
}
