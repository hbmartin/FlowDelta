import FlowDeltaCore

/// Hand-built function deltas for region-collapse tests. A node is a name; base, target and delta IDs differ
/// (`o.`, `n.` and `d.` prefixes), so a test sees whether IDs are mapped between the spaces. An added node or edge is
/// on the target side only, a removed one on the base side only. Regions are recorded on the target graph.
enum CollapseFixture {
    struct Edge {
        let source: String
        let target: String
        let kind: FlowEdgeKind
    }

    /// An edge as the projection draws it, with delta nodes named and summaries called by the names given.
    struct ProjectedEdge: Hashable, CustomStringConvertible {
        let id: StableID
        let source: String
        let target: String
        let kind: FlowEdgeKind
        let label: String?

        var description: String {
            "\(source)>\(target):\(kind.rawValue)" + (label.map { ":\($0)" } ?? "")
        }
    }

    /// ```
    /// var total = 0                 // a
    /// for item in items {           // h, join
    ///     if item > 0 {             // i
    ///         total += item         // p
    ///     } else {
    ///         total -= item         // q
    ///     }
    ///     log(total)                // r
    /// }
    /// return total                  // b (modified unless `states` says otherwise)
    /// ```
    static let names = ["entry", "a", "h", "i", "p", "q", "r", "join", "b", "exit"]
    static let labels = [
        "a": "var total = 0",
        "h": "for item in items",
        "i": "if item > 0",
        "p": "total += item",
        "q": "total -= item",
        "r": "log(total)",
        "join": "loop exit",
        "b": "return total"
    ]
    static let edges = [
        Edge(source: "entry", target: "a", kind: .fallthrough),
        Edge(source: "a", target: "h", kind: .fallthrough),
        Edge(source: "h", target: "i", kind: .conditionTrue),
        Edge(source: "h", target: "join", kind: .conditionFalse),
        Edge(source: "i", target: "p", kind: .conditionTrue),
        Edge(source: "i", target: "q", kind: .conditionFalse),
        Edge(source: "p", target: "r", kind: .fallthrough),
        Edge(source: "q", target: "r", kind: .fallthrough),
        Edge(source: "r", target: "h", kind: .loopBack),
        Edge(source: "join", target: "b", kind: .fallthrough),
        Edge(source: "b", target: "exit", kind: .returnFlow)
    ]
    static let defaultRegions = [
        region("h", .loop, ["h", "i", "p", "q", "r", "join"], continuation: "b"),
        region("i", .if, ["i", "p", "q"], parent: "h", continuation: "r")
    ]

    static func deltaID(_ name: String) -> StableID {
        StableID(rawValue: "d.\(name)")
    }

    static func newID(_ name: String) -> StableID {
        StableID(rawValue: "n.\(name)")
    }

    static func oldID(_ name: String) -> StableID {
        StableID(rawValue: "o.\(name)")
    }

    static func regionID(_ entry: String) -> StableID {
        StableID(rawValue: "region.\(entry)")
    }

    static func edgeID(_ source: String, _ target: String, _ kind: FlowEdgeKind) -> StableID {
        StableID(rawValue: "e.\(source)>\(target).\(kind.rawValue)")
    }

    /// The 0-based line of a node in the target; the base has it 100 lines further down.
    static func line(_ name: String) -> Int {
        order(name) + 1
    }

    static func order(_ name: String) -> Int {
        names.firstIndex(of: name) ?? 0
    }

    static func region(
        _ entry: String,
        _ kind: FlowRegionKind,
        _ members: [String],
        parent: String? = nil,
        continuation: String? = nil
    ) -> FlowRegion {
        FlowRegion(
            id: regionID(entry),
            kind: kind,
            ownerSyntaxID: StableID(rawValue: "syntax.\(entry)"),
            entryID: newID(entry),
            nodeIDs: members.map(newID),
            parentID: parent.map(regionID),
            continuationID: continuation.map(newID)
        )
    }

    static func loopWithIf(
        states: [String: DeltaState] = [:],
        noise: [String: FlowNoiseLevel] = [:],
        edgeStates: [String: DeltaState] = [:],
        regions: [FlowRegion]? = defaultRegions,
        dataEdges: [(String, String, String)] = [],
        reversesInput: Bool = false
    ) -> FunctionFlowDelta {
        let allStates = ["b": DeltaState.modified].merging(states) { $1 }
        return make(
            names: names,
            labels: labels,
            edges: edges,
            states: allStates,
            noise: noise,
            edgeStates: edgeStates,
            regions: regions,
            dataEdges: dataEdges,
            reversesInput: reversesInput
        )
    }

    /// `count` loops one after another, each with an `if` inside; every node is unchanged but one in the first loop.
    static func manyLoops(count: Int) -> FunctionFlowDelta {
        var names = ["entry"]
        var labels: [String: String] = [:]
        var edges: [Edge] = []
        var regions: [FlowRegion] = []
        var previous = "entry"
        for loop in 0 ..< count {
            let member = { (suffix: String) in "\(suffix)\(loop)" }
            let body = ["h", "c1", "c2", "c3", "c4", "c5", "c6", "join"].map(member)
            names += body
            labels[member("h")] = "for x in xs\(loop)"
            labels[member("c1")] = "if x > \(loop)"
            edges += [
                Edge(source: previous, target: member("h"), kind: .fallthrough),
                Edge(source: member("h"), target: member("c1"), kind: .conditionTrue),
                Edge(source: member("h"), target: member("join"), kind: .conditionFalse),
                Edge(source: member("c1"), target: member("c2"), kind: .conditionTrue),
                Edge(source: member("c1"), target: member("c3"), kind: .conditionFalse),
                Edge(source: member("c2"), target: member("c4"), kind: .fallthrough),
                Edge(source: member("c3"), target: member("c4"), kind: .fallthrough),
                Edge(source: member("c4"), target: member("c5"), kind: .fallthrough),
                Edge(source: member("c5"), target: member("c6"), kind: .fallthrough),
                Edge(source: member("c6"), target: member("h"), kind: .loopBack)
            ]
            regions.append(region(member("h"), .loop, body))
            regions.append(region(member("c1"), .if, ["c1", "c2", "c3"].map(member), parent: member("h")))
            previous = member("join")
        }
        names.append("exit")
        edges.append(Edge(source: previous, target: "exit", kind: .fallthrough))
        return make(
            names: names,
            labels: labels,
            edges: edges,
            states: ["c20": .modified],
            noise: [:],
            edgeStates: [:],
            regions: regions,
            dataEdges: [],
            reversesInput: false
        )
    }

    /// The function's edges as `FunctionDeltaProjection` maps them into delta node IDs.
    static func projectedEdges(of function: FunctionFlowDelta, naming: [StableID: String]) -> [ProjectedEdge] {
        let oldToDelta = Dictionary(uniqueKeysWithValues: function.nodes.compactMap { node in
            node.old.map { ($0.id, node.id) }
        })
        let newToDelta = Dictionary(uniqueKeysWithValues: function.nodes.compactMap { node in
            node.new.map { ($0.id, node.id) }
        })
        func name(_ id: StableID?) -> String {
            guard let id else { return "?" }
            return naming[id] ?? (id.rawValue.hasPrefix("d.") ? String(id.rawValue.dropFirst(2)) : id.rawValue)
        }
        let control = function.edges.compactMap { delta -> ProjectedEdge? in
            guard let edge = delta.new ?? delta.old else { return nil }
            let mapping = delta.new == nil ? oldToDelta : newToDelta
            return ProjectedEdge(
                id: delta.id,
                source: name(mapping[edge.source]),
                target: name(mapping[edge.target]),
                kind: edge.kind,
                label: edge.label
            )
        }
        let data = (function.dataFlow?.edges ?? []).compactMap { delta -> ProjectedEdge? in
            guard let edge = delta.new ?? delta.old else { return nil }
            let mapping = delta.new == nil ? oldToDelta : newToDelta
            return ProjectedEdge(
                id: delta.id,
                source: name(mapping[edge.definition]),
                target: name(mapping[edge.use]),
                kind: .dataDependency,
                label: edge.symbol
            )
        }
        return control + data
    }

    // MARK: Building

    // swiftlint:disable:next function_parameter_count
    private static func make(
        names: [String],
        labels: [String: String],
        edges: [Edge],
        states: [String: DeltaState],
        noise: [String: FlowNoiseLevel],
        edgeStates: [String: DeltaState],
        regions: [FlowRegion]?,
        dataEdges: [(String, String, String)],
        reversesInput: Bool
    ) -> FunctionFlowDelta {
        let order = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        func flowNode(_ name: String, side: String) -> FlowNode {
            let position = order[name] ?? 0
            let line = position + 1 + (side == "o" ? 100 : 0)
            let kind: FlowNodeKind = switch name {
            case "entry": .entry
            case "exit": .exit
            default: labels[name]?.hasPrefix("if") == true || labels[name]?.hasPrefix("for") == true
                ? .condition : .basicBlock
            }
            return FlowNode(
                id: StableID(rawValue: "\(side).\(name)"),
                kind: kind,
                label: labels[name] ?? name,
                sourceRanges: kind == .entry || kind == .exit ? [] : [range(line: line)],
                sourceOrder: position
            )
        }
        func state(_ name: String) -> DeltaState {
            states[name] ?? .retained
        }
        var nodes = names.map { name in
            FlowNodeDelta(
                id: deltaID(name),
                old: state(name) == .added ? nil : flowNode(name, side: "o"),
                new: state(name) == .removed ? nil : flowNode(name, side: "n"),
                state: state(name),
                noise: noise[name]
            )
        }
        var edgeDeltas = edges.map { edge in
            let edgeState = edgeStates["\(edge.source)>\(edge.target)"] ?? .retained
            let id = edgeID(edge.source, edge.target, edge.kind)
            return FlowEdgeDelta(
                id: id,
                old: edgeState == .added ? nil : FlowEdge(
                    id: StableID(rawValue: "o.\(id.rawValue)"),
                    source: oldID(edge.source),
                    target: oldID(edge.target),
                    kind: edge.kind
                ),
                new: edgeState == .removed ? nil : FlowEdge(
                    id: StableID(rawValue: "n.\(id.rawValue)"),
                    source: newID(edge.source),
                    target: newID(edge.target),
                    kind: edge.kind
                ),
                state: edgeState
            )
        }
        let data = dataEdges.map { definition, use, symbol in
            DataFlowEdgeDelta(
                id: StableID(rawValue: "data.\(definition)>\(use).\(symbol)"),
                old: DataFlowEdge(symbol: symbol, definition: oldID(definition), use: oldID(use)),
                new: DataFlowEdge(symbol: symbol, definition: newID(definition), use: newID(use)),
                state: .retained
            )
        }
        if reversesInput {
            nodes.reverse()
            edgeDeltas.reverse()
        }
        let graph = { (side: String) in
            ControlFlowGraph(
                entityID: StableID(rawValue: "function"),
                nodes: nodes.compactMap { side == "o" ? $0.old : $0.new },
                edges: edgeDeltas.compactMap { side == "o" ? $0.old : $0.new },
                entryID: StableID(rawValue: "\(side).entry"),
                exitID: StableID(rawValue: "\(side).exit"),
                errorExitID: StableID(rawValue: "\(side).exit"),
                regions: side == "n" ? regions : nil
            )
        }
        return FunctionFlowDelta(
            id: StableID(rawValue: "function.delta"),
            entityChange: EntityChange(kind: .modified, old: nil, new: nil, confidence: nil),
            editScript: nil,
            oldGraph: graph("o"),
            newGraph: graph("n"),
            nodes: nodes,
            edges: edgeDeltas,
            dataFlow: data.isEmpty ? nil : FunctionDataFlowDelta(oldGraph: nil, newGraph: nil, edges: data)
        )
    }

    private static func range(line: Int) -> SourceRange {
        SourceRange(
            start: SourceLocation(utf8Offset: line * 100, utf16Offset: line * 100, line: line, utf16Column: 4),
            end: SourceLocation(utf8Offset: line * 100 + 20, utf16Offset: line * 100 + 20, line: line, utf16Column: 24)
        )
    }
}
