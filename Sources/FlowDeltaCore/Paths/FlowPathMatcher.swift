/// Pairs a function's old and new changed paths and turns them into path changes, as `FlowPathDelta` documents.
struct FlowPathMatcher {
    /// A path change before its steps are read: the kind and the old and new paths' positions in their searches.
    struct Pending {
        let kind: FlowPathChangeKind
        let old: Int?
        let new: Int?
    }

    /// A path and the search that found it.
    private struct Located {
        let search: FlowPathSearch
        let path: FlowPathSearch.Path

        var signature: FlowPathSignature {
            search.signature(of: path)
        }

        var terminal: FlowPathTerminal {
            search.terminal(of: path)
        }

        /// The graph IDs of the path's start and decision edges. They tell it apart from every other path of its
        /// graph: wherever a path does not record its branch, it has one way to go.
        var identity: [String] {
            let index = search.graph.index
            return [index.nodeIDs[path.start].rawValue] + path.decisions.map { index.edges[$0].id.rawValue }
        }
    }

    /// The keys a path pairs by.
    private struct Keys {
        /// The start and every decision, with branch keys.
        let full: [String]
        /// The start and the decisions at nodes that decide in both graphs.
        let shared: [String]
        /// The terminal's kind and loop header, which say how the path ends.
        let end: [String]
        /// The terminal's last statement, which only breaks ties between paths that end the same way.
        let last: [String]
    }

    /// The rounds paths pair in, by the keys each compares. The third round is the one that may retarget.
    private static let rounds: [@Sendable (Keys) -> [[String]]] = [
        { [$0.full, $0.end, $0.last] },
        { [$0.full, $0.end] },
        { [$0.full] },
        { [$0.shared, $0.end, $0.last] },
        { [$0.shared, $0.end] }
    ]

    let functionID: StableID
    let old: FlowPathSearch?
    let new: FlowPathSearch?

    /// Every path change, in report order.
    func changes() -> [Pending] {
        let shared = sharedDecisions()
        let oldKeys = old.map { search in search.paths.map { keys(of: $0, in: search, shared: shared) } } ?? []
        let newKeys = new.map { search in search.paths.map { keys(of: $0, in: search, shared: shared) } } ?? []
        var oldPartner = [Int?](repeating: nil, count: oldKeys.count)
        var newPartner = [Int?](repeating: nil, count: newKeys.count)
        var retargeted = [Bool](repeating: false, count: newKeys.count)
        for (round, key) in Self.rounds.enumerated() {
            var waiting: [[[String]]: [Int]] = [:]
            for path in oldKeys.indices.reversed() where oldPartner[path] == nil {
                waiting[key(oldKeys[path]), default: []].append(path)
            }
            for path in newKeys.indices where newPartner[path] == nil {
                let match = key(newKeys[path])
                guard let partner = waiting[match]?.popLast() else { continue }
                oldPartner[partner] = path
                newPartner[path] = partner
                retargeted[path] = round == 2 && oldKeys[partner].end != newKeys[path].end
            }
        }
        var pending: [Pending] = newKeys.indices.map { path in
            guard let partner = newPartner[path] else { return Pending(kind: .added, old: nil, new: path) }
            return Pending(kind: retargeted[path] ? .retargeted : .modified, old: partner, new: path)
        }
        pending += oldKeys.indices.filter { oldPartner[$0] == nil }.map { Pending(kind: .removed, old: $0, new: nil) }
        let rank: [FlowPathChangeKind: Int] = [.added: 0, .removed: 1, .retargeted: 2, .modified: 3]
        return pending.sorted { lhs, rhs in
            let left = (rank[lhs.kind] ?? 0, lhs.new ?? lhs.old ?? 0)
            let right = (rank[rhs.kind] ?? 0, rhs.new ?? rhs.old ?? 0)
            return left < right
        }
    }

    /// The path change `pending` describes, with its steps.
    func change(for pending: Pending) -> FlowPathChange? {
        let oldPath = pending.old.flatMap { position in old.map { Located(search: $0, path: $0.paths[position]) } }
        let newPath = pending.new.flatMap { position in new.map { Located(search: $0, path: $0.paths[position]) } }
        guard let primary = newPath ?? oldPath else { return nil }
        let steps = steps(old: oldPath, new: newPath)
        let signature = primary.signature
        let oldSignature = newPath == nil ? nil : oldPath?.signature
        var components = [functionID.rawValue, pending.kind.rawValue]
        if let oldPath {
            components += ["old"] + oldPath.identity
        }
        if let newPath {
            components += ["new"] + newPath.identity
        }
        return FlowPathChange(
            id: StableID(namespace: "flow-path", components: components),
            kind: pending.kind,
            signature: signature,
            oldSignature: oldSignature == signature ? nil : oldSignature,
            steps: steps,
            terminal: primary.terminal,
            oldTerminal: pending.kind == .retargeted ? oldPath?.terminal : nil,
            oldTerminalLabel: pending.kind == .retargeted ? oldPath
                .flatMap { $0.search.lastStatementLabel(of: $0.path) } : nil,
            oldEdgeIDs: oldPath.map { $0.search.edgeIDs(of: $0.path) },
            newEdgeIDs: newPath.map { $0.search.edgeIDs(of: $0.path) }
        )
    }

    // MARK: Keys

    /// The delta IDs of nodes that decide in both graphs (`FlowPathGraph.decides`). A node whose only other way out
    /// is an implicit throw, such as `try load()`, does not decide, so it is not shared with a condition it becomes.
    private func sharedDecisions() -> Set<StableID> {
        guard let old, let new, !old.paths.isEmpty, !new.paths.isEmpty else { return [] }
        func decisions(_ graph: FlowPathGraph) -> Set<StableID> {
            Set(graph.decides.indices.filter { graph.decides[$0] }.map { graph.deltaIDs[$0] })
        }
        return decisions(old.graph).intersection(decisions(new.graph))
    }

    private func keys(of path: FlowPathSearch.Path, in search: FlowPathSearch, shared: Set<StableID>) -> Keys {
        let graph = search.graph
        var full = [graph.deltaIDs[path.start].rawValue]
        var sharedKey = full
        for edge in path.decisions {
            let node = graph.deltaIDs[graph.index.edgeSources[edge]]
            let decision = [node.rawValue, graph.branchKeys[edge]]
            full += decision
            if shared.contains(node) {
                sharedKey += decision
            }
        }
        let terminal = search.terminal(of: path)
        return Keys(
            full: full,
            shared: sharedKey,
            end: [terminal.kind.rawValue, terminal.headerID?.rawValue ?? ""],
            last: [terminal.lastStatementID?.rawValue ?? ""]
        )
    }

    // MARK: Steps

    /// The steps of one path, or of an old and a new path merged.
    private func steps(old: Located?, new: Located?) -> [FlowPathStep] {
        let oldNodes = old.map { $0.search.nodes(of: $0.path) } ?? []
        let newNodes = new.map { $0.search.nodes(of: $0.path) } ?? []
        let oldKeys = old?.search.graph.keys ?? []
        let newKeys = new?.search.graph.keys ?? []
        let merged = Self.merged(old: oldNodes.map { oldKeys[$0] }, new: newNodes.map { newKeys[$0] })
        let oldSteps = old.map { StepSource(graph: $0.search.graph, nodes: oldNodes) }
        let newSteps = new.map { StepSource(graph: $0.search.graph, nodes: newNodes) }
        var steps: [FlowPathStep] = []
        steps.reserveCapacity(merged.count)
        for entry in merged {
            if let index = entry.new, let newSteps {
                steps.append(newSteps.step(index, presence: entry.old == nil ? .new : .both))
            } else if let index = entry.old, let oldSteps {
                steps.append(oldSteps.step(index, presence: .old))
            }
        }
        return steps
    }

    /// One path's nodes and the graph facts its steps read.
    private struct StepSource {
        let nodes: [Int]
        let deltaIDs: [StableID]
        let labels: [String]
        let states: [DeltaState]

        init(graph: FlowPathGraph, nodes: [Int]) {
            self.nodes = nodes
            deltaIDs = graph.deltaIDs
            labels = graph.labels
            states = graph.states
        }

        func step(_ index: Int, presence: FlowPathPresence) -> FlowPathStep {
            let node = nodes[index]
            return FlowPathStep(nodeID: deltaIDs[node], label: labels[node], state: states[node], presence: presence)
        }
    }

    /// The steps of an old and a new path as one list of positions in each, by node key. A key both paths take
    /// appears once, in the new path's order; a key only one takes appears where that path takes it. Each path takes
    /// a key at most once. The work is sized by the paths, not by how many keys the graphs have.
    static func merged(old: [Int], new: [Int]) -> [(old: Int?, new: Int?)] {
        if old == new {
            return old.indices.map { ($0, $0) }
        }
        if old.isEmpty || new.isEmpty {
            return old.indices.map { ($0, nil) } + new.indices.map { (nil, $0) }
        }
        var oldSlot = [Int: Int](minimumCapacity: old.count)
        for (slot, key) in old.enumerated() {
            oldSlot[key] = slot
        }
        let onNew = Set(new)
        var listed = Set<Int>(minimumCapacity: old.count + new.count)
        var merged: [(old: Int?, new: Int?)] = []
        merged.reserveCapacity(old.count + new.count)
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < old.count || newIndex < new.count {
            if oldIndex < old.count, listed.contains(old[oldIndex]) {
                oldIndex += 1
            } else if newIndex < new.count, listed.contains(new[newIndex]) {
                newIndex += 1
            } else if oldIndex < old.count, !onNew.contains(old[oldIndex]) {
                listed.insert(old[oldIndex])
                merged.append((oldIndex, nil))
                oldIndex += 1
            } else if newIndex < new.count {
                let key = new[newIndex]
                listed.insert(key)
                merged.append((oldSlot[key], newIndex))
                newIndex += 1
            } else {
                // Unreachable: an old key on the new path was listed with it.
                oldIndex += 1
            }
        }
        return merged
    }
}
