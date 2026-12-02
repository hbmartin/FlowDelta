@testable import FlowDeltaCore
import XCTest

/// Hand-built function deltas for path tests. Nodes are names in source order; a name in both graphs is one paired
/// node, so it is retained unless the test marks it modified or affected.
enum PathFixture {
    struct Edge {
        let source: String
        let target: String
        let kind: FlowEdgeKind
        let label: String?
    }

    struct Graph {
        var names: [String]
        var edges: [Edge]
        var labels: [String: String] = [:]
        /// Names of nodes a builder synthesized, such as a loop's join.
        var synthesized: Set<String> = []
    }

    static func edge(_ source: String, _ target: String, _ kind: FlowEdgeKind, _ label: String? = nil) -> Edge {
        Edge(source: source, target: target, kind: kind, label: label)
    }

    static func deltaID(_ name: String) -> StableID {
        StableID(rawValue: "d.\(name)")
    }

    static func graphID(_ side: String, _ name: String) -> StableID {
        StableID(rawValue: "\(side).\(name)")
    }

    static func graph(_ side: String, _ spec: Graph) -> ControlFlowGraph {
        let deciding: Set<FlowEdgeKind> = [.conditionTrue, .conditionFalse, .switchCase]
        let conditions = Set(spec.edges.filter { deciding.contains($0.kind) }.map(\.source))
        let nodes = spec.names.enumerated().map { order, name in
            let kind: FlowNodeKind = switch name {
            case "entry": .entry
            case "exit": .exit
            case "error": .errorExit
            default: conditions.contains(name) ? .condition : .basicBlock
            }
            return FlowNode(
                id: graphID(side, name),
                kind: kind,
                label: spec.labels[name] ?? name,
                sourceOrder: order,
                synthesis: spec.synthesized.contains(name)
                    ? FlowNodeSynthesis(role: "join", ownerSyntaxID: graphID(side, "owner.\(name)")) : nil
            )
        }
        return ControlFlowGraph(
            entityID: StableID(rawValue: "function"),
            nodes: nodes,
            edges: spec.edges.map {
                FlowEdge(
                    source: graphID(side, $0.source),
                    target: graphID(side, $0.target),
                    kind: $0.kind,
                    label: $0.label
                )
            },
            entryID: graphID(side, "entry"),
            exitID: graphID(side, "exit"),
            errorExitID: graphID(side, "error")
        )
    }

    /// A delta between `old` and `new`. Edges pair when both ends pair and their kinds match, as the delta builder
    /// pairs them; a paired edge whose label differs is modified.
    static func function(
        old: Graph?,
        new: Graph?,
        modified: Set<String> = [],
        affected: Set<String> = [],
        noise: [String: FlowNoiseLevel] = [:],
        name: String = "shippingTotal(_:)"
    ) -> FunctionFlowDelta {
        let oldGraph = old.map { graph("old", $0) }
        let newGraph = new.map { graph("new", $0) }
        let oldNames = old?.names ?? []
        let oldNameSet = Set(oldNames)
        let newNames = Set(new?.names ?? [])
        let oldByID = Dictionary(uniqueKeysWithValues: (oldGraph?.nodes ?? []).map { ($0.id, $0) })
        let newByID = Dictionary(uniqueKeysWithValues: (newGraph?.nodes ?? []).map { ($0.id, $0) })
        var nodes: [FlowNodeDelta] = []
        for name in oldNames + (new?.names ?? []).filter({ !oldNameSet.contains($0) }) {
            let oldNode = oldByID[graphID("old", name)]
            let newNode = newByID[graphID("new", name)]
            let state: DeltaState = if oldNode == nil {
                .added
            } else if newNode == nil {
                .removed
            } else if modified.contains(name) {
                .modified
            } else {
                affected.contains(name) ? .affected : .retained
            }
            nodes.append(FlowNodeDelta(id: deltaID(name), old: oldNode, new: newNode, state: state, noise: noise[name]))
        }
        let range = SourceRange(
            start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0),
            end: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        )
        let entity = SourceEntity(
            id: StableID(rawValue: "entity.\(name)"),
            kind: .function,
            name: name,
            qualifiedName: name,
            path: "Sources/Checkout/Shipping.swift",
            range: range,
            body: SyntaxNode(id: StableID(rawValue: "body.\(name)"), kind: "statements", range: range, text: "")
        )
        return FunctionFlowDelta(
            id: StableID(rawValue: "function.\(name)"),
            entityChange: EntityChange(
                kind: old == nil ? .added : new == nil ? .removed : .modified,
                old: old == nil ? nil : entity,
                new: new == nil ? nil : entity,
                confidence: nil
            ),
            editScript: nil,
            oldGraph: oldGraph,
            newGraph: newGraph,
            nodes: nodes,
            edges: edgeDeltas(old: oldGraph, new: newGraph, paired: oldNameSet.intersection(newNames))
        )
    }

    private static func edgeDeltas(
        old: ControlFlowGraph?,
        new: ControlFlowGraph?,
        paired: Set<String>
    ) -> [FlowEdgeDelta] {
        func name(_ id: StableID) -> String {
            String(id.rawValue.drop { $0 != "." }.dropFirst())
        }
        var unmatched: [[String]: [FlowEdge]] = [:]
        for edge in (new?.edges ?? []).reversed() {
            unmatched[[name(edge.source), name(edge.target), edge.kind.rawValue], default: []].append(edge)
        }
        var deltas: [FlowEdgeDelta] = []
        for edge in old?.edges ?? [] {
            let key = [name(edge.source), name(edge.target), edge.kind.rawValue]
            let isPaired = paired.contains(key[0]) && paired.contains(key[1])
            guard isPaired, let counterpart = unmatched[key]?.popLast() else {
                deltas.append(FlowEdgeDelta(id: edgeDeltaID(edge, nil), old: edge, new: nil, state: .removed))
                continue
            }
            deltas.append(FlowEdgeDelta(
                id: edgeDeltaID(edge, counterpart),
                old: edge,
                new: counterpart,
                state: edge.label == counterpart.label ? .retained : .modified
            ))
        }
        let added = (new?.edges ?? []).filter { edge in
            unmatched[[name(edge.source), name(edge.target), edge.kind.rawValue]]?.contains(edge) == true
        }
        deltas += added.map { FlowEdgeDelta(id: edgeDeltaID(nil, $0), old: nil, new: $0, state: .added) }
        return deltas
    }

    private static func edgeDeltaID(_ old: FlowEdge?, _ new: FlowEdge?) -> StableID {
        StableID(namespace: "edge-delta", components: [old?.id.rawValue ?? "", new?.id.rawValue ?? ""])
    }

    /// The same function with its graphs' and its delta's node and edge arrays shuffled.
    static func shuffled(_ function: FunctionFlowDelta, seed: UInt64) -> FunctionFlowDelta {
        var generator = PathShuffleGenerator(seed: seed)
        func shuffle(_ graph: ControlFlowGraph?) -> ControlFlowGraph? {
            graph.map {
                ControlFlowGraph(
                    entityID: $0.entityID,
                    nodes: $0.nodes.shuffled(using: &generator),
                    edges: $0.edges.shuffled(using: &generator),
                    entryID: $0.entryID,
                    exitID: $0.exitID,
                    errorExitID: $0.errorExitID,
                    regions: $0.regions
                )
            }
        }
        return FunctionFlowDelta(
            id: function.id,
            entityChange: function.entityChange,
            editScript: function.editScript,
            oldGraph: shuffle(function.oldGraph),
            newGraph: shuffle(function.newGraph),
            nodes: function.nodes.shuffled(using: &generator),
            edges: function.edges.shuffled(using: &generator),
            dataFlow: function.dataFlow,
            classifications: function.classifications
        )
    }
}

/// A seeded generator, so shuffles are the same on every run and platform.
struct PathShuffleGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

extension FlowPathDelta {
    /// The changes of `kind`.
    func changes(_ kind: FlowPathChangeKind) -> [FlowPathChange] {
        paths.filter { $0.kind == kind }
    }
}

extension FlowPathSignature {
    /// The decisions as `name:branch` with fixture names, such as `g:else`.
    var described: [String] {
        decisions.map { decision in
            let name = decision.nodeID.rawValue.hasPrefix("d.") ? String(decision.nodeID.rawValue.dropFirst(2))
                : decision.nodeID.rawValue
            return "\(name):\(decision.branch.label ?? decision.branch.kind.rawValue)"
        }
    }
}
