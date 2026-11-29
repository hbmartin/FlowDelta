public enum FlowWalkthroughStepKind: String, Codable, Hashable, Sendable {
    case declaration
    case controlFlow
}

/// One stop in a walkthrough of a function's changes.
public struct FlowWalkthroughStep: Codable, Hashable, Sendable, Identifiable {
    /// The function delta's ID and the step's first node, so a step keeps its identity across reloads.
    public let id: String
    public let functionID: StableID
    public let functionName: String
    /// The nodes the step highlights, in reading order.
    public let nodeIDs: [StableID]
    /// The nodes whose context the step changes, in ID order.
    public let affectedNodeIDs: [StableID]
    public let narration: String
    /// The target declaration, or the base declaration for a removal. Absent in older exports.
    public let entityID: StableID?
    /// Nil for a statement step and in older exports.
    public let kind: FlowWalkthroughStepKind?
    /// The changed control-edge IDs for a control-flow step.
    public let edgeIDs: [StableID]?
}

/// Orders a revision's visible changes into steps a reviewer can follow one at a time.
public enum FlowWalkthrough {
    /// The steps for every function in `order` (triage order by default), using the nodes `policy` shows.
    public static func steps(
        for report: RevisionFlowDeltaReport,
        policy: FlowNoisePolicy,
        functionOrder order: [StableID]? = nil
    ) -> [FlowWalkthroughStep] {
        let functions = FlowTriage.sections(for: report, groupsByConcern: false)
            .flatMap(\.entries).compactMap(\.function)
        guard let order else { return steps(for: functions, policy: policy) }
        let byID = Dictionary(grouping: functions, by: \.id)
        var nextIndex: [StableID: Int] = [:]
        let ordered = order.compactMap { id -> FunctionFlowDelta? in
            let index = nextIndex[id, default: 0]
            guard let matches = byID[id], matches.indices.contains(index) else { return nil }
            nextIndex[id] = index + 1
            return matches[index]
        }
        return steps(for: ordered, policy: policy)
    }

    package static func steps(for functions: [FunctionFlowDelta], policy: FlowNoisePolicy) -> [FlowWalkthroughStep] {
        let counts = Dictionary(grouping: functions, by: \.id).mapValues(\.count)
        return functions.flatMap {
            steps(
                for: FlowNoiseFilter.apply(policy, to: $0).function,
                disambiguate: counts[$0.id, default: 0] > 1,
                policy: policy
            )
        }
    }

    /// The declaration, changed statements in control order, and remaining changed control edges.
    public static func steps(for function: FunctionFlowDelta) -> [FlowWalkthroughStep] {
        steps(for: function, disambiguate: false, policy: .showAll)
    }

    private static func steps(
        for function: FunctionFlowDelta, disambiguate: Bool, policy: FlowNoisePolicy
    ) -> [FlowWalkthroughStep] {
        let entityID = function.entityChange.entityID
        let prefix = disambiguate ? "\(function.id.rawValue)#\(entityID?.rawValue ?? "")" : function.id.rawValue
        let statements = function.nodes.filter { ($0.new ?? $0.old)?.isSynthetic == false }
        let reordered = FlowNoiseFilter.reorderedNodeIDs(in: function)
        let changed = statements.filter {
            $0.state == .added || $0.state == .removed ||
                ($0.state == .modified && !(reordered.contains($0.id) && policy.hides($0.noise)))
        }
        var result: [FlowWalkthroughStep] = []
        if let narration = declarationNarration(for: function.entityChange, hasChangedStatements: !changed.isEmpty) {
            result.append(FlowWalkthroughStep(
                id: "\(prefix)#declaration",
                functionID: function.id,
                functionName: function.displayName,
                nodeIDs: [],
                affectedNodeIDs: [],
                narration: narration,
                entityID: entityID,
                kind: .declaration,
                edgeIDs: nil
            ))
        }
        result += statementSteps(for: function, changed: changed, prefix: prefix)
        result += controlFlowSteps(
            for: function, statements: statements, changed: changed, reordered: reordered, prefix: prefix
        )
        return result
    }

    private static func declarationNarration(for change: EntityChange, hasChangedStatements: Bool) -> String? {
        if let old = change.old, let new = change.new, !old.hasSameDeclarationHeader(as: new) {
            return "Changes the declaration of \(code(new.qualifiedName))."
        }
        guard !hasChangedStatements else { return nil }
        switch change.kind {
        case .added: return change.new.map { "Adds the declaration of \(code($0.qualifiedName))." }
        case .removed: return change.old.map { "Removes the declaration of \(code($0.qualifiedName))." }
        default: return nil
        }
    }

    private static func statementSteps(
        for function: FunctionFlowDelta, changed: [FlowNodeDelta], prefix: String
    ) -> [FlowWalkthroughStep] {
        guard !changed.isEmpty else { return [] }
        let order = readingOrder(of: function)
        let key = { (node: FlowNodeDelta) in
            (order[node.id] ?? Int.max, node.new?.sourceOrder ?? node.old?.sourceOrder ?? Int.max, node.id)
        }
        let chunks = components(of: Set(changed.map(\.id)), in: function)
            .map { chunk in changed.filter { chunk.contains($0.id) }.sorted { key($0) < key($1) } }
            .sorted { key($0[0]) < key($1[0]) }
        return chunks.map { chunk in
            let ids = Set(chunk.map(\.id))
            let affected = function.nodes.filter { node in node.causality.contains { ids.contains($0.triggerID) } }
            return FlowWalkthroughStep(
                id: "\(prefix)#\(chunk[0].id.rawValue)",
                functionID: function.id,
                functionName: function.displayName,
                nodeIDs: chunk.map(\.id),
                affectedNodeIDs: affected.map(\.id).sorted(),
                narration: narration(for: chunk, affected: affected, triggers: ids),
                entityID: function.entityChange.entityID,
                kind: nil,
                edgeIDs: nil
            )
        }
    }

    private static func controlFlowSteps(
        for function: FunctionFlowDelta,
        statements: [FlowNodeDelta],
        changed: [FlowNodeDelta],
        reordered: Set<StableID>,
        prefix: String
    ) -> [FlowWalkthroughStep] {
        let real = Set(statements.flatMap { [$0.old?.id, $0.new?.id].compactMap(\.self) })
        let covered = Set(changed.flatMap { [$0.old?.id, $0.new?.id].compactMap(\.self) })
        let ordered = statements.filter { reordered.contains($0.id) }.sorted {
            ($0.new?.sourceOrder ?? Int.max, $0.id) < ($1.new?.sourceOrder ?? Int.max, $1.id)
        }
        let moved = Set(ordered.flatMap { [$0.old?.id, $0.new?.id].compactMap(\.self) })
        var result: [FlowWalkthroughStep] = []
        var narratedEdges: Set<StableID> = []
        if ordered.count >= 2 {
            narratedEdges = Set(function.edges.compactMap { delta in
                guard delta.state == .added || delta.state == .removed, let edge = delta.new ?? delta.old,
                      edge.kind == .fallthrough, moved.contains(edge.source) || moved.contains(edge.target)
                else { return nil }
                return delta.id
            })
            let labels = ordered.prefix(2).map { code($0.new?.label) }.joined(separator: " and ")
            let more = ordered.count - 2
            let suffix = more == 0 ? "" : more == 1 ? " and 1 more statement" : " and \(more) more statements"
            result.append(FlowWalkthroughStep(
                id: "\(prefix)#reorder",
                functionID: function.id,
                functionName: function.displayName,
                nodeIDs: ordered.map(\.id),
                affectedNodeIDs: [],
                narration: "Reorders \(labels)\(suffix).",
                entityID: function.entityChange.entityID,
                kind: .controlFlow,
                edgeIDs: narratedEdges.sorted()
            ))
        }
        let edges = function.edges.filter { delta in
            guard delta.state != .retained, !narratedEdges.contains(delta.id),
                  let edge = delta.new ?? delta.old else { return false }
            let endpoints = [edge.source, edge.target]
            return !real.isDisjoint(with: endpoints) && covered.isDisjoint(with: endpoints)
        }
        guard !edges.isEmpty else { return result }
        let count = edges.count == 1 ? "1 edge" : "\(edges.count) edges"
        result.append(FlowWalkthroughStep(
            id: "\(prefix)#control-flow",
            functionID: function.id,
            functionName: function.displayName,
            nodeIDs: [],
            affectedNodeIDs: [],
            narration: "Changes control flow (\(count)).",
            entityID: function.entityChange.entityID,
            kind: .controlFlow,
            edgeIDs: edges.map(\.id)
        ))
        return result
    }

    // MARK: Narration

    static func narration(for chunk: [FlowNodeDelta], affected: [FlowNodeDelta], triggers: Set<StableID>) -> String {
        let first = chunk[0]
        let others = chunk.count - 1
        let more = others == 0 ? "" : others == 1 ? " and 1 more statement" : " and \(others) more statements"
        let rewrite = chunk.allSatisfy { $0.noise == .rewrite } ? " (equivalent rewrite)" : ""
        let action = if chunk.allSatisfy({ $0.state == .added }) {
            "Adds \(code(first.new?.label))\(more)"
        } else if chunk.allSatisfy({ $0.state == .removed }) {
            "Removes \(code(first.old?.label))\(more)"
        } else if others == 0, let old = first.old?.label, let new = first.new?.label {
            "Changes \(code(old)) to \(code(new))"
        } else {
            "Changes \(code(first.new?.label ?? first.old?.label))\(more)"
        }
        guard !affected.isEmpty else { return action + rewrite }
        let bases = Set(affected.flatMap { $0.causality.filter { triggers.contains($0.triggerID) }.map(\.basis) })
        let basis = bases.count > 1 ? "control and data" : bases.contains(.data) ? "data" : "control"
        let nodes = affected.count == 1 ? "1 node" : "\(affected.count) nodes"
        return "\(action)\(rewrite) — affects \(nodes) by \(basis)."
    }

    /// A Markdown code span whose backtick fence is longer than any backtick run in the label, padded when the label
    /// starts or ends with a backtick, as CommonMark requires.
    static func code(_ label: String?) -> String {
        let text = (label ?? "").replacingOccurrences(of: "\n", with: " ")
        var longest = 0
        var run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating: "`", count: longest + 1)
        let padded = text.hasPrefix("`") || text.hasSuffix("`") ? " \(text) " : text
        return fence + padded + fence
    }

    // MARK: Graph

    /// Each delta node's position in a reverse postorder of the target graph, then of the base graph for nodes the
    /// target no longer has.
    static func readingOrder(of function: FunctionFlowDelta) -> [StableID: Int] {
        var deltaIDByNew: [StableID: StableID] = [:]
        var deltaIDByOld: [StableID: StableID] = [:]
        for node in function.nodes {
            if let new = node.new {
                deltaIDByNew[new.id] = node.id
            }
            if let old = node.old {
                deltaIDByOld[old.id] = node.id
            }
        }
        var order: [StableID: Int] = [:]
        for (graph, deltaIDs) in [(function.newGraph, deltaIDByNew), (function.oldGraph, deltaIDByOld)] {
            guard let graph else { continue }
            for graphID in reversePostorder(of: graph) {
                if let id = deltaIDs[graphID], order[id] == nil {
                    order[id] = order.count
                }
            }
        }
        return order
    }

    private static func reversePostorder(of graph: ControlFlowGraph) -> [StableID] {
        var visited: Set<StableID> = []
        var postorder: [StableID] = []
        var stack: [(id: StableID, successors: [StableID])] = []
        let successors = { (id: StableID) in graph.outgoing(from: id).map(\.target).sorted() }
        visited.insert(graph.entryID)
        stack.append((graph.entryID, successors(graph.entryID)))
        while !stack.isEmpty {
            if let next = stack[stack.count - 1].successors.first {
                stack[stack.count - 1].successors.removeFirst()
                if visited.insert(next).inserted {
                    stack.append((next, successors(next)))
                }
            } else {
                postorder.append(stack.removeLast().id)
            }
        }
        return postorder.reversed()
    }

    /// Connected components of `members` over the function's control edges, in either graph.
    private static func components(of members: Set<StableID>, in function: FunctionFlowDelta) -> [Set<StableID>] {
        var deltaIDByNew: [StableID: StableID] = [:]
        var deltaIDByOld: [StableID: StableID] = [:]
        for node in function.nodes {
            if let new = node.new {
                deltaIDByNew[new.id] = node.id
            }
            if let old = node.old {
                deltaIDByOld[old.id] = node.id
            }
        }
        var neighbors: [StableID: Set<StableID>] = [:]
        func connect(_ source: StableID?, _ target: StableID?) {
            guard let source, let target, source != target, members.contains(source),
                  members.contains(target) else { return }
            neighbors[source, default: []].insert(target)
            neighbors[target, default: []].insert(source)
        }
        for edge in function.newGraph?.edges ?? [] {
            connect(deltaIDByNew[edge.source], deltaIDByNew[edge.target])
        }
        for edge in function.oldGraph?.edges ?? [] {
            connect(deltaIDByOld[edge.source], deltaIDByOld[edge.target])
        }
        var remaining = members
        var result: [Set<StableID>] = []
        while let start = remaining.min() {
            var component: Set<StableID> = [start]
            var pending = [start]
            remaining.remove(start)
            while let next = pending.popLast() {
                for neighbor in neighbors[next, default: []] where remaining.remove(neighbor) != nil {
                    component.insert(neighbor)
                    pending.append(neighbor)
                }
            }
            result.append(component)
        }
        return result
    }
}
