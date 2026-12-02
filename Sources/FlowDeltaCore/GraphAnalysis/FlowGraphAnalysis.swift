/// Dominance, control dependence, loops, regions and an acyclic order for one control-flow graph.
///
/// Everything is computed over the graph's control edges (every kind but `.dataDependency`), with nodes and edges
/// in graph order, so results are the same on every run and platform.
///
/// **Implicit exceptions.** An edge is *exceptional* when it is a `.throwFlow` edge, or a `.deferredFlow` edge into
/// a node whose every outgoing edge is exceptional (the `defer` or `finally` copies a throw runs on its way out). It
/// is *implicit* when its source also has a non-exceptional outgoing edge, as a Swift statement containing `try`
/// that can either fall through or throw. With `ignoresImplicitExceptions`, implicit edges are left out of the
/// post-dominator tree and of control dependence, so a `try` statement is not a decision point and the statements
/// after it do not depend on it; nodes reached only through implicit edges (catch dispatch and handlers, the copies
/// a throw runs) have no controllers from those edges. Implicit edges still count for the index, reachability,
/// forward dominance, loops, regions and the topological order. A `throw` statement, whose only way out is its
/// throw, keeps its edge, so the conditions that guard it still control it.
public struct FlowGraphAnalysis: Sendable {
    public struct Options: Hashable, Sendable {
        /// Whether implicit exception edges are left out of post-dominance and control dependence.
        public var ignoresImplicitExceptions: Bool

        public init(ignoresImplicitExceptions: Bool = true) {
            self.ignoresImplicitExceptions = ignoresImplicitExceptions
        }
    }

    public let options: Options
    /// The graph's control edges.
    public let index: FlowGraphIndex
    /// Dominators from the entry over every control edge.
    public let dominators: DominatorTree
    /// Post-dominators over the control edges, without implicit exception edges when the options ignore them.
    public let postDominators: DominatorTree
    public let controlDependence: ControlDependence
    public let loops: LoopForest
    /// The implicit exception edges left out of post-dominance and control dependence; empty when none are ignored.
    public let implicitExceptionEdgeIDs: Set<StableID>
    /// Every node once: the nodes the entry reaches in a topological order of the control edges without back and
    /// irreducible edges, taking the earliest ready node in graph order, then the unreachable nodes in graph order.
    public let acyclicTopologicalOrder: [StableID]
    private let recordedRegions: [FlowRegion]?

    public init(_ graph: ControlFlowGraph, options: Options = .init()) {
        self.options = options
        let index = FlowGraphIndex(graph)
        let dominators = DominatorTree(index, entryID: graph.entryID, exitIDs: [], direction: .dominators)
        let implicit = options.ignoresImplicitExceptions
            ? Self.implicitExceptionEdges(in: index)
            : [Bool](repeating: false, count: index.edges.count)
        let dependenceIndex = implicit.contains(true) ? index.keepingEdges { !implicit[$0] } : index
        let postDominators = DominatorTree(
            dependenceIndex,
            entryID: graph.entryID,
            exitIDs: [graph.exitID, graph.errorExitID],
            direction: .postDominators
        )
        let loops = LoopForest(index, dominators: dominators)
        self.index = index
        self.dominators = dominators
        self.postDominators = postDominators
        controlDependence = ControlDependence(dependenceIndex, postDominators: postDominators)
        self.loops = loops
        implicitExceptionEdgeIDs = Set(index.edges.indices.filter { implicit[$0] }.map { index.edges[$0].id })
        acyclicTopologicalOrder = Self.topologicalOrder(index, dominators: dominators, loops: loops)
        recordedRegions = graph.regions
    }

    /// The graph's recorded regions when it has any (even none), otherwise the regions
    /// `FlowRegionAnalysis.hammocks` recovers. Hammocks are computed on each access, so keep the result.
    public var regions: [FlowRegion] {
        recordedRegions ?? FlowRegionAnalysis.hammocks(index, dominators: dominators, postDominators: postDominators)
    }

    /// Whether each index edge is an implicit exception edge.
    static func implicitExceptionEdges(in index: FlowGraphIndex) -> [Bool] {
        let count = index.nodeCount
        // Outgoing edges not yet known to be exceptional; a node whose count reaches zero only throws.
        var unresolved = index.outgoingEdges.map { edges in edges.count { index.edges[$0].kind != .throwFlow } }
        var throwsOnly = [Bool](repeating: false, count: count)
        var pending = (0 ..< count).filter { unresolved[$0] == 0 && !index.outgoingEdges[$0].isEmpty }
        for node in pending {
            throwsOnly[node] = true
        }
        while let node = pending.popLast() {
            for edge in index.incomingEdges[node] where index.edges[edge].kind == .deferredFlow {
                let source = index.edgeSources[edge]
                unresolved[source] -= 1
                if unresolved[source] == 0, !throwsOnly[source] {
                    throwsOnly[source] = true
                    pending.append(source)
                }
            }
        }
        return index.edges.indices.map { edge in
            let kind = index.edges[edge].kind
            let isExceptional = kind == .throwFlow || (kind == .deferredFlow && throwsOnly[index.edgeTargets[edge]])
            return isExceptional && unresolved[index.edgeSources[edge]] > 0
        }
    }

    /// Kahn's algorithm over the forward edges between reachable nodes, earliest graph position first.
    private static func topologicalOrder(
        _ index: FlowGraphIndex,
        dominators: DominatorTree,
        loops: LoopForest
    ) -> [StableID] {
        let count = index.nodeCount
        let reachable = (0 ..< count).map { dominators.isReachable(position: $0) }
        let forward = index.edges.indices.filter { edge in
            reachable[index.edgeSources[edge]] && !loops.isRetreating[edge]
        }
        var waiting = [Int](repeating: 0, count: count)
        for edge in forward {
            waiting[index.edgeTargets[edge]] += 1
        }
        var isForward = [Bool](repeating: false, count: index.edges.count)
        for edge in forward {
            isForward[edge] = true
        }
        var ready = PositionHeap()
        for node in 0 ..< count where reachable[node] && waiting[node] == 0 {
            ready.push(node)
        }
        var emitted = [Bool](repeating: false, count: count)
        var order: [Int] = []
        order.reserveCapacity(count)
        while let node = ready.pop() {
            emitted[node] = true
            order.append(node)
            for edge in index.outgoingEdges[node] where isForward[edge] {
                let target = index.edgeTargets[edge]
                waiting[target] -= 1
                if waiting[target] == 0 {
                    ready.push(target)
                }
            }
        }
        // Reachable nodes are all emitted, since removing retreating edges leaves no cycle among them.
        order += (0 ..< count).filter { !emitted[$0] }
        return order.map { index.nodeIDs[$0] }
    }
}
