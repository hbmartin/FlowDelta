import FlowDeltaCore

/// Hand-built branch reports for the conflict preview tests.
///
/// A base function is a list of statements on zero-based lines with control and def-use edges between them. Each
/// branch edits it by modifying, removing or adding statements, which gives a function delta whose old graph is the
/// base graph. Base node IDs are `<function>.<statement>`, and a branch's new node IDs are
/// `<branch>.<function>.<statement>`, so the tests notice when new IDs are read as base IDs.
enum ConflictFixture {
    static let cartPath = "Sources/Cart.swift"

    static func location(line: Int, column: Int = 0) -> SourceLocation {
        SourceLocation(
            utf8Offset: line * 100 + column,
            utf16Offset: line * 100 + column,
            line: line,
            utf16Column: column
        )
    }

    static func range(_ lines: ClosedRange<Int>) -> SourceRange {
        SourceRange(start: location(line: lines.lowerBound), end: location(line: lines.upperBound, column: 1))
    }

    struct Statement {
        let id: String
        var kind: FlowNodeKind = .basicBlock
        let label: String
        let lines: ClosedRange<Int>
    }

    struct Edge {
        let source: String
        let target: String
        var kind: FlowEdgeKind = .fallthrough
    }

    struct Use {
        let symbol: String
        let definition: String
        let use: String
    }

    struct Function {
        let name: String
        let qualifiedName: String
        var path = cartPath
        var container: [String] = ["Cart"]
        let lines: ClosedRange<Int>
        let statements: [Statement]
        /// Control edges between statement IDs, `entry` and `exit`.
        let edges: [Edge]
        let data: [Use]
        var kind = EntityKind.method
        /// The body's lines and text, when it does not span the whole declaration.
        var body: Body?

        func id(_ local: String) -> StableID {
            StableID(rawValue: "\(name).\(local)")
        }

        var entity: SourceEntity {
            ConflictFixture.entity(
                name,
                qualifiedName: qualifiedName,
                path: path,
                container: container,
                lines: lines,
                kind: kind,
                body: body
            )
        }
    }

    /// `Cart.shippingTotal(items:)`:
    ///
    ///      2  var total = 0                s1
    ///      3  for item in items {          s2
    ///      4      let price = item.price   s3
    ///      5      if price > 10 {          s4
    ///      6          total += price       s5
    ///      7          count += 1           s6
    ///      8      }
    ///      9  }
    ///     10  return total                 s7
    static let shippingTotal = Function(
        name: "shippingTotal",
        qualifiedName: "Cart.shippingTotal(items:)",
        lines: 1 ... 11,
        statements: [
            Statement(id: "s1", label: "var total = 0", lines: 2 ... 2),
            Statement(id: "s2", kind: .condition, label: "for item in items", lines: 3 ... 3),
            Statement(id: "s3", label: "let price = item.price", lines: 4 ... 4),
            Statement(id: "s4", kind: .condition, label: "if price > 10", lines: 5 ... 5),
            Statement(id: "s5", label: "total += price", lines: 6 ... 6),
            Statement(id: "s6", label: "count += 1", lines: 7 ... 7),
            Statement(id: "s7", label: "return total", lines: 10 ... 10)
        ],
        edges: [
            Edge(source: "entry", target: "s1"),
            Edge(source: "s1", target: "s2"),
            Edge(source: "s2", target: "s3", kind: .conditionTrue),
            Edge(source: "s3", target: "s4"),
            Edge(source: "s4", target: "s5", kind: .conditionTrue),
            Edge(source: "s5", target: "s6"),
            Edge(source: "s6", target: "s2", kind: .loopBack),
            Edge(source: "s4", target: "s2", kind: .conditionFalse),
            Edge(source: "s2", target: "s7", kind: .conditionFalse),
            Edge(source: "s7", target: "exit", kind: .returnFlow)
        ],
        data: [
            Use(symbol: "items", definition: "entry", use: "s2"),
            Use(symbol: "item", definition: "s2", use: "s3"),
            Use(symbol: "price", definition: "s3", use: "s4"),
            Use(symbol: "price", definition: "s3", use: "s5"),
            Use(symbol: "total", definition: "s1", use: "s5"),
            Use(symbol: "total", definition: "s1", use: "s7"),
            Use(symbol: "total", definition: "s5", use: "s7"),
            Use(symbol: "total", definition: "s5", use: "s5"),
            Use(symbol: "count", definition: "s6", use: "s6")
        ]
    )

    /// A function of straight-line statements `s1`, `s2`, … on the lines after `firstLine`.
    static func straight(
        _ name: String,
        path: String,
        container: [String] = [],
        firstLine: Int = 20,
        statements labels: [String]
    ) -> Function {
        let statements = labels.enumerated().map { index, label in
            Statement(id: "s\(index + 1)", label: label, lines: (firstLine + index + 1) ... (firstLine + index + 1))
        }
        let chain = ["entry"] + statements.map(\.id) + ["exit"]
        return Function(
            name: name,
            qualifiedName: (container + [name]).joined(separator: ".") + "()",
            path: path,
            container: container,
            lines: firstLine ... (firstLine + labels.count + 1),
            statements: statements,
            edges: zip(chain, chain.dropFirst()).map { Edge(source: $0, target: $1) },
            data: []
        )
    }

    /// A declaration's body: its lines, the column it starts at and its text.
    struct Body {
        let lines: ClosedRange<Int>
        var column = 0
        let text: String
    }

    /// A declaration on `lines`, whose body spans them all unless `body` says otherwise.
    static func entity(
        _ name: String,
        qualifiedName: String,
        path: String,
        container: [String],
        lines: ClosedRange<Int>,
        kind: EntityKind = .method,
        header: [String] = ["func", "(", ")"],
        body: Body? = nil
    ) -> SourceEntity {
        SourceEntity(
            id: StableID(rawValue: "entity.\(path).\(qualifiedName)"),
            kind: kind,
            name: name,
            qualifiedName: qualifiedName,
            path: path,
            range: range(lines),
            body: SyntaxNode(
                id: StableID(rawValue: "body.\(qualifiedName)"),
                kind: "block",
                range: body.map { body in
                    SourceRange(
                        start: location(line: body.lines.lowerBound, column: body.column),
                        end: location(line: body.lines.upperBound, column: body.column + 1)
                    )
                } ?? range(lines),
                text: body?.text ?? name
            ),
            declarationHeader: header,
            containerPath: container
        )
    }

    /// A statement a branch adds, reading `reads` as (symbol, defining statement) pairs.
    struct Addition {
        let id: String
        let label: String
        /// The base or added statement the addition runs into: every edge into it enters the addition instead.
        var before: String?
        /// The statement the addition runs after, when `before` is nil: every edge out of it leaves the addition
        /// instead.
        var after: String?
        /// The addition's line on the branch; by default the first line of `before`.
        var line: Int?
        /// Whether nothing runs into the addition, as with code after a `return`. It runs into the exit.
        var detached = false
        var reads: [(symbol: String, definition: String)] = []
    }

    struct Edit {
        var modified: [String: String] = [:]
        var removed: Set<String> = []
        var added: [Addition] = []
        /// Noise by statement ID, for modified, removed or added statements.
        var noise: [String: FlowNoiseLevel] = [:]
        /// The new base name and qualified name of a renamed function.
        var renamed: (name: String, qualifiedName: String)?
        /// The function's new declaration header, such as one with another parameter.
        var header: [String]?
        /// The function's new container path, as when its type is renamed.
        var container: [String]?
    }

    // MARK: Deltas

    static func delta(_ function: Function, branch: String, _ edit: Edit) -> FunctionFlowDelta {
        let newID = { (local: String) in StableID(rawValue: "\(branch).\(function.name).\(local)") }
        let base = baseNodes(function)
        var newNodes: [String: FlowNode] = [:]
        var order: [String: Int] = [:]
        for (local, node) in base where !edit.removed.contains(local) {
            newNodes[local] = FlowNode(
                id: newID(local),
                kind: node.kind,
                label: edit.modified[local] ?? node.label,
                sourceRanges: node.sourceRanges,
                sourceOrder: node.sourceOrder
            )
            order[local] = node.sourceOrder
        }
        var edges = baseEdges(function).compactMap { edge -> (String, String, FlowEdgeKind)? in
            guard !edit.removed.contains(edge.source) else { return nil }
            return (edge.source, survivor(of: edge.target, in: function, removed: edit.removed), edge.kind)
        }
        for addition in edit.added {
            let line = addition.line ?? addition.before.flatMap { newNodes[$0]?.sourceRanges.first?.start.line }
            let sourceOrder = if let before = addition.before {
                (order[before] ?? 0) - 5 + edit.added.count { $0.before == before }
            } else {
                (order[addition.after ?? ""] ?? 0) + edit.added.count { $0.after == addition.after }
            }
            newNodes[addition.id] = FlowNode(
                id: newID(addition.id),
                kind: .basicBlock,
                label: addition.label,
                sourceRanges: line.map { [range($0 ... $0)] } ?? [],
                sourceOrder: sourceOrder
            )
            order[addition.id] = sourceOrder
            edges = insert(addition, into: edges)
        }
        var nodes = base.sorted { $0.key < $1.key }.map { local, old -> FlowNodeDelta in
            let state: DeltaState = edit.removed.contains(local) ? .removed
                : edit.modified[local] != nil ? .modified : .retained
            return FlowNodeDelta(
                id: StableID(rawValue: "delta.\(branch).\(function.name).\(local)"),
                old: old,
                new: newNodes[local],
                state: state,
                noise: state == .retained ? nil : edit.noise[local]
            )
        }
        nodes += edit.added.map { addition in
            FlowNodeDelta(
                id: StableID(rawValue: "delta.\(branch).\(function.name).\(addition.id)"),
                old: nil,
                new: newNodes[addition.id],
                state: .added,
                noise: edit.noise[addition.id]
            )
        }
        let newGraph = graph(function, nodes: Array(newNodes.values), edges: edges, id: newID)
        let dataEdges = function.data.compactMap { use -> DataFlowEdge? in
            guard newNodes[use.definition] != nil, newNodes[use.use] != nil else { return nil }
            return DataFlowEdge(symbol: use.symbol, definition: newID(use.definition), use: newID(use.use))
        } + edit.added.flatMap { addition in
            addition.reads.map {
                DataFlowEdge(symbol: $0.symbol, definition: newID($0.definition), use: newID(addition.id))
            }
        }
        return FunctionFlowDelta(
            id: StableID(rawValue: "function.\(branch).\(function.name)"),
            entityChange: entityChange(function, edit),
            editScript: nil,
            oldGraph: baseGraph(function),
            newGraph: newGraph,
            nodes: nodes,
            edges: edgeDeltas(function, branch: branch, newEdges: edges),
            dataFlow: FunctionDataFlowDelta(
                oldGraph: baseDataGraph(function),
                newGraph: DataFlowGraph(entityID: function.entity.id, edges: dataEdges),
                edges: []
            )
        )
    }

    /// The function's entity change: modified, with a new name or header when the edit gives one.
    private static func entityChange(_ function: Function, _ edit: Edit) -> EntityChange {
        guard edit.renamed != nil || edit.header != nil || edit.container != nil else {
            return EntityChange(kind: .modified, old: function.entity, new: function.entity, confidence: nil)
        }
        let entity = Self.entity(
            edit.renamed?.name ?? function.name,
            qualifiedName: edit.renamed?.qualifiedName ?? function.qualifiedName,
            path: function.path,
            container: edit.container ?? function.container,
            lines: function.lines,
            kind: function.kind,
            header: edit.header ?? function.entity.declarationHeader ?? [],
            body: function.body
        )
        return EntityChange(
            kind: edit.renamed == nil ? .modified : .renamed,
            old: function.entity,
            new: entity,
            confidence: nil
        )
    }

    /// `edges` with `addition` inserted before or after its statement, or running into the exit when detached.
    private static func insert(
        _ addition: Addition,
        into edges: [(String, String, FlowEdgeKind)]
    ) -> [(String, String, FlowEdgeKind)] {
        if addition.detached {
            return edges + [(addition.id, "exit", .fallthrough)]
        }
        if let before = addition.before {
            return edges.map { $0.1 == before ? ($0.0, addition.id, $0.2) : $0 } + [(addition.id, before, .fallthrough)]
        }
        guard let after = addition.after else { return edges }
        return edges.map { $0.0 == after ? (addition.id, $0.1, $0.2) : $0 } + [(after, addition.id, .fallthrough)]
    }

    /// The delta of a branch that removes the whole function.
    static func removal(_ function: Function, branch: String) -> FunctionFlowDelta {
        let base = baseNodes(function)
        return FunctionFlowDelta(
            id: StableID(rawValue: "function.\(branch).\(function.name)"),
            entityChange: EntityChange(kind: .removed, old: function.entity, new: nil, confidence: nil),
            editScript: nil,
            oldGraph: baseGraph(function),
            newGraph: nil,
            nodes: base.map { local, old in
                FlowNodeDelta(
                    id: StableID(rawValue: "delta.\(branch).\(function.name).\(local)"),
                    old: old,
                    new: nil,
                    state: .removed
                )
            },
            edges: baseGraph(function).edges.map { edge in
                FlowEdgeDelta(id: edge.id, old: edge, new: nil, state: .removed)
            },
            dataFlow: FunctionDataFlowDelta(oldGraph: baseDataGraph(function), newGraph: nil, edges: [])
        )
    }

    /// The delta of a branch that adds `function`.
    static func addition(_ function: Function, branch: String) -> FunctionFlowDelta {
        let newID = { (local: String) in StableID(rawValue: "\(branch).\(function.name).\(local)") }
        let nodes = baseNodes(function).map { local, node in
            FlowNode(
                id: newID(local),
                kind: node.kind,
                label: node.label,
                sourceRanges: node.sourceRanges,
                sourceOrder: node.sourceOrder
            )
        }
        let edges = baseEdges(function).map { ($0.source, $0.target, $0.kind) }
        return FunctionFlowDelta(
            id: StableID(rawValue: "function.\(branch).\(function.name)"),
            entityChange: EntityChange(kind: .added, old: nil, new: function.entity, confidence: nil),
            editScript: nil,
            oldGraph: nil,
            newGraph: graph(function, nodes: nodes, edges: edges, id: newID),
            nodes: nodes.map { node in
                FlowNodeDelta(id: StableID(rawValue: "delta.\(node.id.rawValue)"), old: nil, new: node, state: .added)
            },
            edges: []
        )
    }

    /// An entity change a branch adds outside any function delta, such as a type.
    static func added(
        _ name: String,
        qualifiedName: String,
        path: String = cartPath,
        container: [String] = ["Cart"],
        lines: ClosedRange<Int> = 30 ... 32,
        kind: EntityKind = .method
    ) -> EntityChange {
        let entity = entity(
            name,
            qualifiedName: qualifiedName,
            path: path,
            container: container,
            lines: lines,
            kind: kind
        )
        return EntityChange(kind: .added, old: nil, new: entity, confidence: nil)
    }

    /// A branch's report. Each file's comparison has the base and branch revisions.
    static func report(
        _ branch: String,
        base: String = "base",
        functions: [FunctionFlowDelta],
        entities: [EntityChange] = [],
        callGraph: CallGraph? = nil,
        baseTexts: [String: String] = [:]
    ) -> RevisionFlowDeltaReport {
        let changes = functions.map(\.entityChange) + entities
        let paths = Set(changes.compactMap { $0.old?.path ?? $0.new?.path })
        let files = paths.sorted().map { path in
            let fileChanges = changes.filter { ($0.old?.path ?? $0.new?.path) == path }
            let hasOld = fileChanges.contains { $0.old != nil }
            let old = hasOld ? SourceSnapshot(
                path: path,
                revision: RevisionIdentity(base),
                language: .swift,
                text: baseTexts[path] ?? "base\n"
            ) : nil
            return FileFlowDelta(
                comparison: FileComparison(
                    old: old,
                    new: SourceSnapshot(path: path, revision: RevisionIdentity(branch), language: .swift, text: "x\n")
                ),
                entityChanges: fileChanges,
                functionDeltas: functions.filter { $0.path == path || $0.entityChange.old?.path == path }
            )
        }
        return RevisionFlowDeltaReport(
            base: RevisionIdentity(base),
            target: RevisionIdentity(branch),
            files: files,
            callGraph: callGraph
        )
    }

    // MARK: Graph parts

    private static func baseNodes(_ function: Function) -> [String: FlowNode] {
        var nodes: [String: FlowNode] = [
            "entry": FlowNode(id: function.id("entry"), kind: .entry, label: "Entry", sourceOrder: 0),
            "exit": FlowNode(id: function.id("exit"), kind: .exit, label: "Exit", sourceOrder: 10000),
            "errorExit": FlowNode(
                id: function.id("errorExit"),
                kind: .errorExit,
                label: "Error Exit",
                sourceOrder: 10001
            )
        ]
        for (index, statement) in function.statements.enumerated() {
            nodes[statement.id] = FlowNode(
                id: function.id(statement.id),
                kind: statement.kind,
                label: statement.label,
                sourceRanges: [range(statement.lines)],
                sourceOrder: (index + 1) * 10
            )
        }
        return nodes
    }

    private static func baseEdges(_ function: Function) -> [Edge] {
        function.edges
    }

    static func baseGraph(_ function: Function) -> ControlFlowGraph {
        graph(
            function,
            nodes: Array(baseNodes(function).values),
            edges: function.edges.map { ($0.source, $0.target, $0.kind) },
            id: function.id
        )
    }

    static func baseDataGraph(_ function: Function) -> DataFlowGraph {
        DataFlowGraph(
            entityID: function.entity.id,
            edges: function.data.map {
                DataFlowEdge(symbol: $0.symbol, definition: function.id($0.definition), use: function.id($0.use))
            }
        )
    }

    private static func graph(
        _ function: Function,
        nodes: [FlowNode],
        edges: [(String, String, FlowEdgeKind)],
        id: (String) -> StableID
    ) -> ControlFlowGraph {
        ControlFlowGraph(
            entityID: function.entity.id,
            nodes: nodes,
            edges: edges.map { FlowEdge(source: id($0.0), target: id($0.1), kind: $0.2) },
            entryID: id("entry"),
            exitID: id("exit"),
            errorExitID: id("errorExit")
        )
    }

    /// The first statement at or after `local` that the branch keeps, following fallthrough edges.
    private static func survivor(of local: String, in function: Function, removed: Set<String>) -> String {
        var current = local
        var seen: Set<String> = []
        while removed.contains(current), seen.insert(current).inserted,
              let next = function.edges.first(where: { $0.source == current })?.target
        {
            current = next
        }
        return current
    }

    private static func edgeDeltas(
        _ function: Function,
        branch: String,
        newEdges: [(String, String, FlowEdgeKind)]
    ) -> [FlowEdgeDelta] {
        let newID = { (local: String) in StableID(rawValue: "\(branch).\(function.name).\(local)") }
        let oldKeys = function.edges.map { [$0.source, $0.target, $0.kind.rawValue] }
        let newKeys = newEdges.map { [$0.0, $0.1, $0.2.rawValue] }
        func edge(_ key: [String], id: (String) -> StableID) -> FlowEdge {
            FlowEdge(source: id(key[0]), target: id(key[1]), kind: FlowEdgeKind(rawValue: key[2]) ?? .fallthrough)
        }
        let oldSet = Set(oldKeys)
        let newSet = Set(newKeys)
        let all = oldSet.union(newSet).sorted { $0.lexicographicallyPrecedes($1) }
        return all.map { key in
            let old = oldSet.contains(key) ? edge(key, id: function.id) : nil
            let new = newSet.contains(key) ? edge(key, id: newID) : nil
            let state: DeltaState = old == nil ? .added : new == nil ? .removed : .retained
            return FlowEdgeDelta(
                id: StableID(rawValue: "edge.\(branch).\(function.name).\(key.joined(separator: "."))"),
                old: old,
                new: new,
                state: state
            )
        }
    }
}
