/// Which decisions control whether each node runs, computed from a post-dominator tree with the algorithm of
/// Ferrante, Ottenstein and Warren ("The Program Dependence Graph and Its Use in Optimization", 1987).
///
/// Node `n` is control dependent on node `c` through edge `c → s` when `n` post-dominates `s` but does not strictly
/// post-dominate `c`: taking that edge guarantees `n` runs, while another edge of `c` can avoid it. Only nodes with
/// two or more successors can control anything. A loop header controls itself through the edge into its body. The
/// exit and error exit can be dependents; the virtual sink never is.
public struct ControlDependence: Sendable {
    /// A decision a node depends on: the deciding node and the edge that leads to the node.
    public struct Dependency: Hashable, Sendable {
        public let controller: StableID
        public let edge: FlowEdge

        public init(controller: StableID, edge: FlowEdge) {
            self.controller = controller
            self.edge = edge
        }
    }

    private struct Link: Sendable {
        /// The other node: the controller in a node's controller list, the dependent in a controller's list.
        let node: Int
        /// The deciding edge's position in the index.
        let edge: Int
    }

    private let index: FlowGraphIndex
    private let controllerLinks: [[Link]]
    private let dependentLinks: [[Link]]

    /// Computes control dependence over the edges of `index`. `postDominators` must be the post-dominator tree of
    /// the same index; an edge it was not built from would make dependences that do not hold.
    public init(_ index: FlowGraphIndex, postDominators: DominatorTree) {
        self.index = index
        var controllers = [[Link]](repeating: [], count: index.nodeCount)
        var dependents = [[Link]](repeating: [], count: index.nodeCount)
        for edge in index.edges.indices {
            let controller = index.edgeSources[edge]
            let successor = index.edgeTargets[edge]
            guard postDominators.isReachable(position: controller), postDominators.isReachable(position: successor),
                  !postDominators.dominates(position: successor, position: controller)
            else { continue }
            // Every node from the successor up to, but not including, the controller's immediate post-dominator.
            let stop = postDominators.parent(ofPosition: controller)
            var current: Int? = successor
            while let node = current, node != stop, node != postDominators.sinkPosition {
                controllers[node].append(Link(node: controller, edge: edge))
                dependents[controller].append(Link(node: node, edge: edge))
                current = postDominators.parent(ofPosition: node)
            }
        }
        controllerLinks = controllers.map { $0.sorted { ($0.node, $0.edge) < ($1.node, $1.edge) } }
        dependentLinks = dependents.map { $0.sorted { ($0.node, $0.edge) < ($1.node, $1.edge) } }
    }

    /// The decisions `id` depends on, ordered by controller in graph order, then by edge in graph edge order.
    public func controllers(of id: StableID) -> [Dependency] {
        guard let position = index.position(of: id) else { return [] }
        return controllerLinks[position].map {
            Dependency(controller: index.nodeIDs[$0.node], edge: index.edges[$0.edge])
        }
    }

    /// The nodes that depend on `id`, in graph order; with `edgeID`, only those that depend on it through that edge.
    public func dependents(of id: StableID, via edgeID: StableID? = nil) -> [StableID] {
        guard let position = index.position(of: id) else { return [] }
        var result: [Int] = []
        for link in dependentLinks[position] where edgeID == nil || index.edges[link.edge].id == edgeID {
            if result.last != link.node {
                result.append(link.node)
            }
        }
        return result.map { index.nodeIDs[$0] }
    }

    /// Every node whose decisions `id` depends on, directly or through other decisions. `id` itself is included
    /// only when it controls itself, as a loop header does.
    public func transitiveControllers(of id: StableID) -> Set<StableID> {
        guard let position = index.position(of: id) else { return [] }
        return closure(from: controllerLinks[position].map(\.node), links: controllerLinks)
    }

    /// Every node that depends on `id`, directly or through other decisions; with `edgeID`, the first step must take
    /// that edge.
    public func transitiveDependents(of id: StableID, via edgeID: StableID? = nil) -> Set<StableID> {
        guard let position = index.position(of: id) else { return [] }
        let first = dependentLinks[position].filter { edgeID == nil || index.edges[$0.edge].id == edgeID }
        return closure(from: first.map(\.node), links: dependentLinks)
    }

    private func closure(from start: [Int], links: [[Link]]) -> Set<StableID> {
        var visited = [Bool](repeating: false, count: index.nodeCount)
        var pending: [Int] = []
        for node in start where !visited[node] {
            visited[node] = true
            pending.append(node)
        }
        while let current = pending.popLast() {
            for link in links[current] where !visited[link.node] {
                visited[link.node] = true
                pending.append(link.node)
            }
        }
        return Set(visited.indices.filter { visited[$0] }.map { index.nodeIDs[$0] })
    }
}
