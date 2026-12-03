#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import FlowDeltaCore
import FlowDeltaLayout
import Foundation

/// The 0.3 layout, kept as a reference: set-based dominators for back edges, longest-path ranks, rows that start at
/// `rank × (row height + spacing)`, and nodes packed left to right in source order.
enum LegacyGraphLayout {
    /// Control edges whose target dominates their source, by the iterative set-based rule.
    static func backEdgeIDs(_ graph: ControlFlowGraph) -> Set<StableID> {
        let edges = graph.edges.filter { $0.kind != .dataDependency }
        let all = Set(graph.nodes.map(\.id))
        var dominators = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, all) })
        dominators[graph.entryID] = [graph.entryID]
        var changed = true
        while changed {
            changed = false
            for node in graph.nodes where node.id != graph.entryID {
                let predecessors = edges.filter { $0.target == node.id }.map(\.source)
                var next = predecessors.first.map { dominators[$0, default: all] } ?? []
                for predecessor in predecessors.dropFirst() {
                    next.formIntersection(dominators[predecessor, default: all])
                }
                next.insert(node.id)
                if next != dominators[node.id] {
                    dominators[node.id] = next
                    changed = true
                }
            }
        }
        return Set(edges.compactMap { dominators[$0.source]?.contains($0.target) == true ? $0.id : nil })
    }

    /// The node frames the 0.3 layout produced with default sizes and no anchors.
    static func frames(
        _ graph: ControlFlowGraph,
        configuration: GraphLayoutConfiguration = .init()
    ) -> [StableID: CGRect] {
        let backEdges = backEdgeIDs(graph)
        let forward = graph.edges.filter { $0.kind != .dataDependency && !backEdges.contains($0.id) }
        var ranks = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, 0) })
        for _ in 0 ..< max(1, graph.nodes.count) {
            var changed = false
            for edge in forward where ranks[edge.source, default: 0] + 1 > ranks[edge.target, default: 0] {
                ranks[edge.target] = ranks[edge.source, default: 0] + 1
                changed = true
            }
            if !changed {
                break
            }
        }
        let allowance = CGFloat(backEdges.count) * configuration.backEdgeLaneSpacing
        let size = configuration.defaultNodeSize
        var frames: [StableID: CGRect] = [:]
        for (rank, nodes) in Dictionary(grouping: graph.nodes, by: { ranks[$0.id, default: 0] }) {
            var x = configuration.contentInsets + allowance
            let y = configuration.contentInsets + CGFloat(rank) * (size.height + configuration.verticalSpacing)
            for node in nodes.sorted(by: { ($0.sourceOrder, $0.id) < ($1.sourceOrder, $1.id) }) {
                frames[node.id] = CGRect(origin: CGPoint(x: x, y: y), size: size)
                x += size.width + configuration.horizontalSpacing
            }
        }
        return frames
    }
}

/// Graph builders and geometric checks shared by the layout tests.
enum LayoutFixture {
    static func id(_ name: String) -> StableID {
        StableID(rawValue: name)
    }

    /// A graph whose nodes take their source order from `names`; `entry`, `exit` and `error` name the ends.
    static func graph(
        _ names: [String],
        _ edges: [(String, String, FlowEdgeKind)],
        entry: String = "entry",
        exit: String = "exit",
        errorExit: String? = nil
    ) -> ControlFlowGraph {
        let nodes = names.enumerated().map { offset, name in
            FlowNode(
                id: id(name),
                kind: name == entry ? .entry : name == exit ? .exit : name == errorExit ? .errorExit : .basicBlock,
                label: name,
                sourceOrder: offset
            )
        }
        return ControlFlowGraph(
            entityID: id("function"),
            nodes: nodes,
            edges: edges.map { FlowEdge(source: id($0.0), target: id($0.1), kind: $0.2) },
            entryID: id(entry),
            exitID: id(exit),
            errorExitID: id(errorExit ?? exit)
        )
    }

    /// The target graph of the review fixture's `shippingTotal`, as the analyzer builds it, with the sizes the review
    /// measures for its labels:
    ///
    /// ```swift
    /// func shippingTotal(_ items: [Item], priority: Bool) -> Int {
    ///     guard !items.isEmpty else { return 0 }
    ///     var total = 0
    ///     for item in items {
    ///         if item.requiresTax {
    ///             total += item.price + item.tax
    ///         } else {
    ///             total += item.price
    ///         }
    ///     }
    ///     if priority { total += 15 }
    ///     return total
    /// }
    /// ```
    static func shippingTarget() -> (graph: ControlFlowGraph, sizes: [StableID: CGSize]) {
        let graph = graph(
            [
                "entry", "guard", "return0", "varTotal", "forItems", "afterFor", "ifTax", "addTax", "addPrice",
                "ifPriority", "add15", "returnTotal", "exit", "error"
            ],
            [
                ("entry", "guard", .fallthrough), ("guard", "varTotal", .conditionTrue),
                ("guard", "return0", .conditionFalse), ("return0", "exit", .returnFlow),
                ("varTotal", "forItems", .fallthrough), ("forItems", "ifTax", .conditionTrue),
                ("forItems", "afterFor", .conditionFalse), ("ifTax", "addTax", .conditionTrue),
                ("ifTax", "addPrice", .conditionFalse), ("addTax", "forItems", .loopBack),
                ("addPrice", "forItems", .loopBack), ("afterFor", "ifPriority", .fallthrough),
                ("ifPriority", "add15", .conditionTrue), ("ifPriority", "returnTotal", .conditionFalse),
                ("add15", "returnTotal", .fallthrough), ("returnTotal", "exit", .returnFlow)
            ],
            errorExit: "error"
        )
        var sizes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, CGSize(width: 132, height: 40)) })
        sizes[id("guard")] = CGSize(width: 147, height: 40)
        sizes[id("addTax")] = CGSize(width: 192, height: 40)
        return (graph, sizes)
    }

    /// The Delta graph of the UI tests' `checkout` review, data dependencies included, as the review projects it:
    ///
    /// ```swift
    /// func checkout(_ items: [Item], audit: Bool) -> Int {
    ///     var total = 0
    ///     if audit {
    ///         record("start")
    ///         for item in items {
    ///             if item.isTaxable {
    ///                 total += item.price + item.tax
    ///             } else {
    ///                 total += item.price
    ///             }
    ///         }
    ///     }
    ///     return total
    /// }
    /// ```
    ///
    /// Collapsed, as with Collapse Unchanged on, the loop is one summary node, `forSummary`, and the edges into and
    /// out of the loop are the summary's.
    static func checkout(collapsed: Bool) -> (graph: ControlFlowGraph, sizes: [StableID: CGSize]) {
        let control: [(String, String, FlowEdgeKind)] = [
            ("entry", "varTotal", .fallthrough), ("varTotal", "ifAudit", .fallthrough),
            ("ifAudit", "record", .conditionTrue), ("ifAudit", "returnTotal", .conditionFalse),
            ("returnTotal", "exit", .returnFlow)
        ]
        let data: [(String, String, FlowEdgeKind)] = [
            ("entry", "ifAudit", .dataDependency), ("varTotal", "returnTotal", .dataDependency)
        ]
        let loop: [(String, String, FlowEdgeKind)] = if collapsed {
            [
                ("record", "forSummary", .fallthrough), ("forSummary", "returnTotal", .fallthrough),
                ("forSummary", "returnTotal", .dataDependency), ("entry", "forSummary", .dataDependency),
                ("varTotal", "forSummary", .dataDependency)
            ]
        } else {
            [
                ("record", "forItems", .fallthrough), ("forItems", "ifTaxable", .conditionTrue),
                ("forItems", "afterFor", .conditionFalse), ("ifTaxable", "addTax", .conditionTrue),
                ("ifTaxable", "addPrice", .conditionFalse), ("addTax", "forItems", .loopBack),
                ("addPrice", "forItems", .loopBack), ("afterFor", "returnTotal", .fallthrough),
                ("entry", "forItems", .dataDependency), ("varTotal", "addTax", .dataDependency),
                ("varTotal", "addPrice", .dataDependency), ("forItems", "ifTaxable", .dataDependency),
                ("forItems", "addTax", .dataDependency), ("forItems", "addPrice", .dataDependency),
                ("addTax", "addPrice", .dataDependency), ("addTax", "returnTotal", .dataDependency),
                ("addPrice", "addTax", .dataDependency), ("addPrice", "returnTotal", .dataDependency)
            ]
        }
        let body = collapsed ? ["forSummary"] : ["forItems", "afterFor", "ifTaxable", "addTax", "addPrice"]
        let graph = graph(
            ["entry", "varTotal", "ifAudit", "record"] + body + ["returnTotal", "exit"],
            control + data + loop
        )
        var sizes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, CGSize(width: 132, height: 40)) })
        sizes[id("addTax")] = CGSize(width: 192, height: 40)
        sizes[id("forSummary")] = CGSize(width: 132, height: 58)
        return (graph, sizes)
    }

    /// A random graph whose nodes `n0…` are all reachable from `n0`: each node after the first has an edge from an
    /// earlier node, plus `extraEdgeCount` random edges of any kind.
    static func randomReachable(
        nodeCount: Int,
        extraEdgeCount: Int,
        using generator: inout SplitMix64
    ) -> ControlFlowGraph {
        let control = FlowEdgeKind.allCases.filter { $0 != .dataDependency }
        var edges: [(String, String, FlowEdgeKind)] = []
        for target in 1 ..< max(1, nodeCount) {
            let source = generator.next(below: target)
            edges.append(("n\(source)", "n\(target)", control[generator.next(below: control.count)]))
        }
        for _ in 0 ..< extraEdgeCount {
            let kind = FlowEdgeKind.allCases[generator.next(below: FlowEdgeKind.allCases.count)]
            edges.append(("n\(generator.next(below: nodeCount))", "n\(generator.next(below: nodeCount))", kind))
        }
        let names = (0 ..< nodeCount).map { "n\($0)" }
        return graph(names, edges, entry: "n0", exit: "n\(nodeCount - 1)")
    }

    /// Random measured sizes in the range the review renders: 132–240 points wide and 40–120 tall.
    static func randomSizes(for graph: ControlFlowGraph, using generator: inout SplitMix64) -> [StableID: CGSize] {
        Dictionary(uniqueKeysWithValues: graph.nodes.map { node in
            (node.id, CGSize(
                width: CGFloat(132 + generator.next(below: 109)),
                height: CGFloat(40 + generator.next(below: 81))
            ))
        })
    }

    /// The same graph with its node and edge arrays shuffled, decoded so the model's sorting initializer is bypassed.
    static func shuffled(_ graph: ControlFlowGraph, using generator: inout SplitMix64) throws -> ControlFlowGraph {
        let data = try JSONEncoder().encode(graph)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nodes = object["nodes"] as? [Any],
              let edges = object["edges"] as? [Any]
        else {
            throw CocoaError(.coderInvalidValue)
        }
        object["nodes"] = shuffle(nodes, using: &generator)
        object["edges"] = shuffle(edges, using: &generator)
        return try JSONDecoder().decode(
            ControlFlowGraph.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    private static func shuffle(_ values: [Any], using generator: inout SplitMix64) -> [Any] {
        var values = values
        for index in values.indices.dropLast().reversed() {
            values.swapAt(index, index + generator.next(below: values.count - index))
        }
        return values
    }

    /// Pairs of forward control edges between the same two adjacent ranks whose endpoints are in opposite
    /// horizontal order, measured on the node centers.
    static func adjacentRankCrossings(
        _ graph: ControlFlowGraph,
        frames: [StableID: CGRect],
        ranks: [StableID: Int]
    ) -> Int {
        let edges = graph.edges.filter { edge in
            guard edge.kind != .dataDependency, let source = ranks[edge.source], let target = ranks[edge.target]
            else { return false }
            return target == source + 1
        }
        var crossings = 0
        for (offset, first) in edges.enumerated() {
            for second in edges.dropFirst(offset + 1) where ranks[first.source] == ranks[second.source] {
                guard let firstSource = frames[first.source]?.midX, let secondSource = frames[second.source]?.midX,
                      let firstTarget = frames[first.target]?.midX, let secondTarget = frames[second.target]?.midX
                else { continue }
                if (firstSource - secondSource) * (firstTarget - secondTarget) < 0 {
                    crossings += 1
                }
            }
        }
        return crossings
    }

    /// Whether a polyline segment passes through the interior of `frame`, shrunk by a small tolerance.
    static func segment(_ start: CGPoint, _ end: CGPoint, entersInteriorOf frame: CGRect) -> Bool {
        let inner = frame.insetBy(dx: 0.5, dy: 0.5)
        guard !inner.isNull, !inner.isEmpty else { return false }
        if start.x == end.x {
            return start.x > inner.minX && start.x < inner.maxX
                && max(start.y, end.y) > inner.minY && min(start.y, end.y) < inner.maxY
        }
        if start.y == end.y {
            return start.y > inner.minY && start.y < inner.maxY
                && max(start.x, end.x) > inner.minX && min(start.x, end.x) < inner.maxX
        }
        return inner.contains(start) || inner.contains(end)
    }
}

/// A deterministic generator, so random graphs are the same on every run and platform.
struct SplitMix64 {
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

    mutating func next(below bound: Int) -> Int {
        Int(next() % UInt64(max(1, bound)))
    }
}
