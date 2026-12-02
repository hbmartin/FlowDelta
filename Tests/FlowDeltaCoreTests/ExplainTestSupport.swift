import FlowDeltaCore
import XCTest

/// Hand-built function deltas for explanation tests, shaped like the analyzer's: decisions and loops have
/// header-only ranges, closing braces have no node, and qualified names spell out their parameters. A node is a
/// name; its state decides which sides it is on (added: new only, removed: old only, otherwise both). Lines are
/// 1-based here and 0-based in the models.
enum ExplainFixture {
    static let path = "Sources/Cart.swift"

    struct Cause {
        let trigger: String
        let basis: AffectedBasis
        var mechanism: CausalityMechanism?
        var symbol: String?
    }

    struct Node {
        let name: String
        var state: DeltaState = .retained
        var kind: FlowNodeKind = .basicBlock
        var label: String?
        var oldLabel: String?
        /// The node's 1-based lines in the new file.
        var lines: ClosedRange<Int>?
        /// The node's 1-based lines in the old file; defaults to `lines`.
        var oldLines: ClosedRange<Int>?
        var noise: FlowNoiseLevel?
        var confidence: MatchConfidence?
        var causes: [Cause] = []
        var synthesized = false
        /// The columns the node's ranges start and end at, for nodes beside one another on a line.
        var startColumn = 4
        var endColumn = 40
    }

    struct Edge {
        let source: String
        let target: String
        var kind: FlowEdgeKind = .fallthrough
    }

    static func control(_ trigger: String, _ mechanism: CausalityMechanism? = nil) -> Cause {
        Cause(trigger: trigger, basis: .control, mechanism: mechanism)
    }

    static func data(_ trigger: String, _ symbol: String?, _ mechanism: CausalityMechanism? = nil) -> Cause {
        Cause(trigger: trigger, basis: .data, mechanism: mechanism, symbol: symbol)
    }

    static func edge(_ source: String, _ target: String, _ kind: FlowEdgeKind = .fallthrough) -> Edge {
        Edge(source: source, target: target, kind: kind)
    }

    static func deltaID(_ name: String, in function: String = "shippingTotal") -> StableID {
        StableID(rawValue: "\(function).d.\(name)")
    }

    static func graphID(_ side: String, _ name: String, in function: String = "shippingTotal") -> StableID {
        StableID(rawValue: "\(function).\(side).\(name)")
    }

    static func range(_ lines: ClosedRange<Int>, startColumn: Int = 4, endColumn: Int = 40) -> SourceRange {
        let start = lines.lowerBound - 1
        let end = lines.upperBound - 1
        return SourceRange(
            start: SourceLocation(
                utf8Offset: start * 100 + startColumn,
                utf16Offset: start * 100 + startColumn,
                line: start,
                utf16Column: startColumn
            ),
            end: SourceLocation(
                utf8Offset: end * 100 + endColumn,
                utf16Offset: end * 100 + endColumn,
                line: end,
                utf16Column: endColumn
            )
        )
    }

    /// A function delta named `key` whose nodes follow `entry` and `exit` in source order. Nodes pair by name and
    /// edges by their endpoints; an edge on one side only is added or removed.
    static func function(
        _ key: String = "shippingTotal",
        qualifiedName: String = "Cart.shippingTotal(items: [Item])",
        name: String = "shippingTotal",
        path: String = ExplainFixture.path,
        oldPath: String? = nil,
        lines: ClosedRange<Int>? = 1 ... 11,
        oldLines: ClosedRange<Int>? = nil,
        nodes: [Node],
        edges: [Edge] = [],
        kind: EntityChangeKind? = nil,
        classifications: [FlowChangeClassification] = []
    ) -> FunctionFlowDelta {
        let all = [Node(name: "entry", kind: .entry), Node(name: "exit", kind: .exit)] + nodes
        let oldGraph = graph("old", all.filter { $0.state != .added }, edges: edges, key: key)
        let newGraph = graph("new", all.filter { $0.state != .removed }, edges: edges, key: key)
        let changeKind = kind ?? (nodes.allSatisfy { $0.state == .added } ? .added
            : nodes.allSatisfy { $0.state == .removed } ? .removed : .modified)
        let entity = { (path: String, lines: ClosedRange<Int>) in
            Self.entity(key, qualifiedName: qualifiedName, name: name, path: path, lines: lines)
        }
        return FunctionFlowDelta(
            id: StableID(rawValue: "\(key).function"),
            entityChange: EntityChange(
                kind: changeKind,
                old: changeKind == .added ? nil : (oldLines ?? lines).map { entity(oldPath ?? path, $0) },
                new: changeKind == .removed ? nil : lines.map { entity(path, $0) },
                confidence: changeKind == .modified ? MatchConfidence(tier: .exactName, score: 1) : nil
            ),
            editScript: nil,
            oldGraph: changeKind == .added ? nil : oldGraph,
            newGraph: changeKind == .removed ? nil : newGraph,
            nodes: nodeDeltas(all, old: oldGraph, new: newGraph, key: key),
            edges: edgeDeltas(old: oldGraph, new: newGraph, key: key),
            classifications: classifications
        )
    }

    /// One side's graph of `nodes`, in source order, and the edges between them.
    private static func graph(_ side: String, _ nodes: [Node], edges: [Edge], key: String) -> ControlFlowGraph {
        let isOld = side == "old"
        let names = Set(nodes.map(\.name))
        return ControlFlowGraph(
            entityID: StableID(rawValue: "\(key).entity"),
            nodes: nodes.enumerated().map { order, node in
                FlowNode(
                    id: graphID(side, node.name, in: key),
                    kind: node.kind,
                    label: (isOld ? node.oldLabel : nil) ?? node.label ?? node.name,
                    sourceRanges: (isOld ? node.oldLines ?? node.lines : node.lines).map {
                        [range($0, startColumn: node.startColumn, endColumn: node.endColumn)]
                    } ?? [],
                    sourceOrder: order,
                    synthesis: node.synthesized
                        ? FlowNodeSynthesis(role: "loop-exit", ownerSyntaxID: graphID(side, "owner", in: key)) : nil
                )
            },
            edges: edges.filter { names.contains($0.source) && names.contains($0.target) }.map {
                FlowEdge(
                    id: StableID(rawValue: "\(key).e.\($0.source).\($0.target)"),
                    source: graphID(side, $0.source, in: key),
                    target: graphID(side, $0.target, in: key),
                    kind: $0.kind
                )
            },
            entryID: graphID(side, "entry", in: key),
            exitID: graphID(side, "exit", in: key),
            errorExitID: graphID(side, "error", in: key)
        )
    }

    private static func nodeDeltas(
        _ nodes: [Node],
        old: ControlFlowGraph,
        new: ControlFlowGraph,
        key: String
    ) -> [FlowNodeDelta] {
        nodes.map { node in
            FlowNodeDelta(
                id: deltaID(node.name, in: key),
                old: old.node(id: graphID("old", node.name, in: key)),
                new: new.node(id: graphID("new", node.name, in: key)),
                state: node.state,
                confidence: node.confidence,
                causality: node.causes.map { cause in
                    CausalityLink(
                        triggerID: deltaID(cause.trigger, in: key),
                        affectedID: deltaID(node.name, in: key),
                        basis: cause.basis,
                        explanation: "\(cause.trigger) affects \(node.name).",
                        symbol: cause.symbol,
                        mechanism: cause.mechanism
                    )
                },
                noise: node.noise
            )
        }
    }

    private static func edgeDeltas(old: ControlFlowGraph, new: ControlFlowGraph, key: String) -> [FlowEdgeDelta] {
        let oldByID = Dictionary(uniqueKeysWithValues: old.edges.map { ($0.id, $0) })
        let newByID = Dictionary(uniqueKeysWithValues: new.edges.map { ($0.id, $0) })
        return Set(oldByID.keys).union(newByID.keys).map { id in
            let oldEdge = oldByID[id]
            let newEdge = newByID[id]
            return FlowEdgeDelta(
                id: StableID(rawValue: "\(key).delta.\(id.rawValue)"),
                old: oldEdge,
                new: newEdge,
                state: oldEdge == nil ? .added : newEdge == nil ? .removed : .retained
            )
        }
    }

    /// A declaration of `kind` on the 1-based `lines` of `path`.
    static func entity(
        _ key: String,
        kind: EntityKind = .method,
        qualifiedName: String,
        name: String,
        path: String = ExplainFixture.path,
        lines: ClosedRange<Int>
    ) -> SourceEntity {
        let range = range(lines, startColumn: 0, endColumn: 1)
        return SourceEntity(
            id: StableID(rawValue: "\(key).entity"),
            kind: kind,
            name: name,
            qualifiedName: qualifiedName,
            path: path,
            range: range,
            body: SyntaxNode(id: StableID(rawValue: "\(key).body"), kind: "statements", range: range, text: "")
        )
    }

    /// `Cart.shippingTotal(items: [Item])` in the new file, with the old lines in brackets. Decisions cover only
    /// their headers, and closing braces have no node:
    ///
    ///      1  func shippingTotal(items: [Item]) -> Int {   [1]
    ///      2  guard !items.isEmpty else { return 0 }   g (header), r0 (added)
    ///      3  var total = 0               [2]          t
    ///      4  for item in items {         [3]          f (header)
    ///      5      if item.isTaxable {     [4]          i (header, modified)
    ///      6          total += item.tax   [5]          x (affected: control ← i)
    ///      7      }                       [6]
    ///      8  }                           [7]
    ///      9  let fee = total + 10        [8]          fee (affected: data `total` ← x)
    ///         print(fee)                  [9]          p (removed)
    ///     10  return fee                  [10]         ret (affected: data `fee` ← fee, control ← g)
    ///     11  }                           [11]
    static var shippingTotal: FunctionFlowDelta {
        shippingTotal()
    }

    static func shippingTotal(
        conditionNoise: FlowNoiseLevel? = nil,
        reversedCauses: Bool = false
    ) -> FunctionFlowDelta {
        var retCauses = [data("fee", "fee", .definitionChanged), control("g", .controlContext)]
        if reversedCauses {
            retCauses.reverse()
        }
        return function(
            nodes: [
                Node(
                    name: "g",
                    state: .added,
                    kind: .condition,
                    label: "guard !items.isEmpty",
                    lines: 2 ... 2,
                    endColumn: 24
                ),
                Node(name: "r0", state: .added, label: "return 0", lines: 2 ... 2, startColumn: 32),
                Node(name: "t", label: "var total = 0", lines: 3 ... 3, oldLines: 2 ... 2),
                Node(name: "f", kind: .condition, label: "for item in items", lines: 4 ... 4, oldLines: 3 ... 3),
                Node(
                    name: "i",
                    state: .modified,
                    kind: .condition,
                    label: "if item.isTaxable",
                    oldLabel: "if item.taxable",
                    lines: 5 ... 5,
                    oldLines: 4 ... 4,
                    noise: conditionNoise,
                    confidence: MatchConfidence(tier: .gumTree, score: 0.75)
                ),
                Node(
                    name: "x",
                    state: .affected,
                    label: "total += item.tax",
                    lines: 6 ... 6,
                    oldLines: 5 ... 5,
                    confidence: MatchConfidence(tier: .gumTree, score: 1),
                    causes: [control("i", .controlDependence)]
                ),
                Node(
                    name: "fee",
                    state: .affected,
                    label: "let fee = total + 10",
                    lines: 9 ... 9,
                    oldLines: 8 ... 8,
                    causes: [data("x", "total", .dependencyChanged)]
                ),
                Node(name: "p", state: .removed, label: "print(fee)", oldLines: 9 ... 9),
                Node(name: "ret", state: .affected, label: "return fee", lines: 10 ... 10, causes: retCauses)
            ],
            edges: [
                edge("entry", "g"), edge("g", "r0", .conditionFalse), edge("r0", "exit", .returnFlow),
                edge("g", "t", .conditionTrue), edge("entry", "t"), edge("t", "f"),
                edge("f", "i", .conditionTrue), edge("i", "x", .conditionTrue), edge("i", "f", .conditionFalse),
                edge("x", "f", .loopBack), edge("f", "fee", .conditionFalse), edge("fee", "ret"),
                edge("fee", "p"), edge("p", "ret"), edge("ret", "exit", .returnFlow)
            ]
        )
    }

    /// `Cart.legacyDiscount(_ total: Int)`, removed, on old lines 13–15.
    static var legacyDiscount: FunctionFlowDelta {
        function(
            "legacyDiscount",
            qualifiedName: "Cart.legacyDiscount(_ total: Int)",
            name: "legacyDiscount",
            lines: nil,
            oldLines: 13 ... 15,
            nodes: [Node(name: "d", state: .removed, label: "return total > 100 ? 10 : 0", oldLines: 14 ... 14)],
            edges: [edge("entry", "d"), edge("d", "exit", .returnFlow)]
        )
    }

    static let newText = (1 ... 11).map { "line \($0)" }.joined(separator: "\n")
    static let oldText = (1 ... 16).map { "old line \($0)" }.joined(separator: "\n")

    /// A report filing each function under its path, with `entities` as further entity changes of their files.
    static func report(
        _ functions: [FunctionFlowDelta] = [shippingTotal, legacyDiscount],
        entities: [EntityChange] = [],
        concerns: [FlowConcern]? = nil
    ) -> RevisionFlowDeltaReport {
        let entityPath = { (change: EntityChange) in (change.new ?? change.old)?.path ?? "" }
        let paths = Set(functions.map(\.path) + entities.map(entityPath)).sorted()
        let files = paths.map { path in
            let deltas = functions.filter { $0.path == path }
            let revision = { (name: String, text: String) in
                SourceSnapshot(path: path, revision: RevisionIdentity(name), language: .swift, text: text)
            }
            return FileFlowDelta(
                comparison: FileComparison(old: revision("base", oldText), new: revision("head", newText)),
                entityChanges: deltas.map(\.entityChange) + entities.filter { entityPath($0) == path },
                functionDeltas: deltas
            )
        }
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            files: files,
            concerns: concerns
        )
    }
}
