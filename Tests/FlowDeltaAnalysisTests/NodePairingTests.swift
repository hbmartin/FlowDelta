import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Pins how `MatchedFlowDeltaBuilder` pairs old and new flow nodes and edges, on hand-built graphs whose IDs are
/// readable names. The path has no language, so pairs compare by label and no statement-reorder evidence applies.
final class NodePairingTests: XCTestCase {
    func testEdgePairingIsIndependentOfDictionaryOrder() {
        var generator = SplitMix64(seed: 0xED6E_5EED)
        var summaries: Set<[String]> = []
        // Each build hashes fresh dictionaries of a different size, holding the edges in a different order.
        for padding in 0 ..< 32 {
            let fixture = PairingFixture.ambiguousEdges(padding: padding % 8, generator: &generator)
            let delta = fixture.build()
            let summary = PairingFixture.edgeSummary(delta).filter { !$0.contains("pad") }
            summaries.insert(summary)
            XCTAssertEqual(summary, [
                "control a→b a ⇒ a→b b modified",
                "control – ⇒ a→b c added",
                "control – ⇒ a→b d added",
                "data a→b node ⇒ a→b node retained",
                "data a→b rules ⇒ a→b isMemberTerminator modified",
                "data – ⇒ a→b options added"
            ])
        }
        XCTAssertEqual(summaries.count, 1)
    }
}

/// Hand-built old and new flow graphs, data graphs, syntax trees and syntax mappings for one function.
struct PairingFixture {
    struct Side {
        var nodes: [FlowNode] = []
        var edges: [FlowEdge] = []
        var dataEdges: [DataFlowEdge] = []
        var body: SyntaxNode?
    }

    var old = Side()
    var new = Side()
    var mappings: [(old: String, new: String)] = []

    static func flowID(_ name: String) -> StableID {
        StableID(rawValue: "flow:\(name)")
    }

    static func syntaxID(_ name: String) -> StableID {
        StableID(rawValue: "syntax:\(name)")
    }

    static func name(of id: StableID) -> String {
        String(id.rawValue.drop { $0 != ":" }.dropFirst())
    }

    static func node(
        _ name: String,
        _ kind: FlowNodeKind = .basicBlock,
        label: String? = nil,
        order: Int,
        syntax: [String] = [],
        synthesis: (role: String, owner: String)? = nil
    ) -> FlowNode {
        FlowNode(
            id: flowID(name),
            kind: kind,
            label: label ?? name,
            syntaxIDs: syntax.map(syntaxID),
            sourceOrder: order,
            synthesis: synthesis.map { FlowNodeSynthesis(role: $0.role, ownerSyntaxID: syntaxID($0.owner)) }
        )
    }

    static func edge(_ source: String, _ target: String, _ kind: FlowEdgeKind, _ label: String? = nil) -> FlowEdge {
        FlowEdge(source: flowID(source), target: flowID(target), kind: kind, label: label)
    }

    static func dataEdge(_ symbol: String, _ definition: String, _ use: String) -> DataFlowEdge {
        DataFlowEdge(symbol: symbol, definition: flowID(definition), use: flowID(use))
    }

    /// A syntax node whose ID is `syntax:<name>`.
    static func syntax(_ name: String, _ children: [SyntaxNode] = []) -> SyntaxNode {
        let location = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        return SyntaxNode(
            id: syntaxID(name),
            kind: name,
            range: SourceRange(start: location, end: location),
            text: name,
            children: children
        )
    }

    func build() -> FunctionFlowDelta {
        MatchedFlowDeltaBuilder().build(
            entityChange: EntityChange(
                kind: .modified,
                old: entity(old.body),
                new: entity(new.body),
                confidence: MatchConfidence(tier: .exactName, score: 1)
            ),
            editScript: EditScript(
                mappings: mappings.map {
                    SyntaxMapping(
                        oldID: Self.syntaxID($0.old),
                        newID: Self.syntaxID($0.new),
                        confidence: MatchConfidence(tier: .gumTree, score: 1)
                    )
                },
                operations: []
            ),
            oldGraph: graph(old),
            newGraph: graph(new),
            oldDataGraph: DataFlowGraph(entityID: Self.flowID("entity"), edges: old.dataEdges),
            newDataGraph: DataFlowGraph(entityID: Self.flowID("entity"), edges: new.dataEdges)
        )
    }

    private func entity(_ body: SyntaxNode?) -> SourceEntity {
        let body = body ?? Self.syntax("body")
        return SourceEntity(
            id: Self.flowID("entity"),
            kind: .function,
            name: "run",
            qualifiedName: "run",
            path: "pairing.txt",
            range: body.range,
            body: body
        )
    }

    private func graph(_ side: Side) -> ControlFlowGraph {
        ControlFlowGraph(
            entityID: Self.flowID("entity"),
            nodes: side.nodes + [
                Self.node("entry", .entry, order: -1),
                Self.node("exit", .exit, order: 10000),
                Self.node("error-exit", .errorExit, order: 10001)
            ],
            edges: side.edges,
            entryID: Self.flowID("entry"),
            exitID: Self.flowID("exit"),
            errorExitID: Self.flowID("error-exit")
        )
    }

    /// The paired nodes by name, `old→new`, and each unpaired node as `old→–` or `–→new`, with its state.
    static func nodeSummary(_ delta: FunctionFlowDelta) -> [String] {
        delta.nodes.map { node in
            let old = node.old.map { name(of: $0.id) } ?? "–"
            let new = node.new.map { name(of: $0.id) } ?? "–"
            return "\(old)→\(new) \(node.state.rawValue)"
        }.sorted()
    }

    /// Every control and data edge delta as `old ⇒ new state`, each side named by its endpoints and label.
    static func edgeSummary(_ delta: FunctionFlowDelta) -> [String] {
        func describe(_ edge: FlowEdge?) -> String {
            guard let edge else { return "–" }
            return "\(name(of: edge.source))→\(name(of: edge.target)) \(edge.label ?? "nil")"
        }
        func describe(_ edge: DataFlowEdge?) -> String {
            guard let edge else { return "–" }
            return "\(name(of: edge.definition))→\(name(of: edge.use)) \(edge.symbol)"
        }
        let control = delta.edges.map { "control \(describe($0.old)) ⇒ \(describe($0.new)) \($0.state.rawValue)" }
        let data = (delta.dataFlow?.edges ?? []).map {
            "data \(describe($0.old)) ⇒ \(describe($0.new)) \($0.state.rawValue)"
        }
        return (control + data).sorted()
    }

    /// One old control edge and two old data edges between the same pair of nodes, each with several compatible
    /// new edges, among `padding` unrelated nodes whose edges change the size of every hashed collection.
    static func ambiguousEdges(padding: Int, generator: inout SplitMix64) -> PairingFixture {
        var fixture = PairingFixture()
        let shared = [node("a", .condition, order: 0), node("b", .switchCase, order: 1)]
        let pads = (0 ..< padding).map { node("pad\($0)", order: 2 + $0) }
        let padEdges = (0 ..< padding).map { edge($0 == 0 ? "b" : "pad\($0 - 1)", "pad\($0)", .fallthrough) }
        let padData = (0 ..< padding).map { dataEdge("p\($0)", "a", "pad\($0)") }
        fixture.old.nodes = (shared + pads).shuffled(using: &generator)
        fixture.new.nodes = (shared + pads).shuffled(using: &generator)
        fixture.old.edges = ([edge("a", "b", .switchCase, "a")] + padEdges).shuffled(using: &generator)
        fixture.new.edges = (["d", "b", "c"].map { edge("a", "b", .switchCase, $0) } + padEdges)
            .shuffled(using: &generator)
        fixture.old.dataEdges = ([dataEdge("rules", "a", "b"), dataEdge("node", "a", "b")] + padData)
            .shuffled(using: &generator)
        fixture.new.dataEdges = (["options", "node", "isMemberTerminator"].map { dataEdge($0, "a", "b") } + padData)
            .shuffled(using: &generator)
        return fixture
    }
}
