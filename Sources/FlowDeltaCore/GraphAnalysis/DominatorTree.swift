/// A dominator or post-dominator tree over a `FlowGraphIndex`, built with the iterative algorithm of Cooper, Harvey
/// and Kennedy ("A Simple, Fast Dominance Algorithm", 2001) over reverse postorder.
///
/// Node `d` dominates `n` when every path from the entry to `n` passes through `d`; it post-dominates `n` when every
/// path from `n` to the end of the function passes through `d`. Both relations are reflexive.
///
/// The dominator tree is rooted at the entry. Nodes the entry cannot reach are not in it: they have no immediate
/// dominator, no children, and neither dominate nor are dominated by any node.
///
/// The post-dominator tree is rooted at `virtualSink`, which every path ends at. The sink is fed by the exit IDs,
/// by every dead end (a node with no outgoing edge in the index), and, so that every node is in the tree, by one
/// node of each region that can reach none of those, such as a loop that never exits: the first such node a
/// depth-first postorder from the entry (then from every node in graph order) finishes, which for a loop is its
/// last node, the latch.
public struct DominatorTree: Sendable {
    public enum Direction: Hashable, Sendable {
        case dominators
        case postDominators
    }

    /// The node every path ends at in a post-dominator tree. It is never a node of a graph.
    public static let virtualSink = StableID(rawValue: "flow-analysis:virtual-sink")

    public let direction: Direction
    /// The entry for dominators, or `virtualSink` for post-dominators.
    public let rootID: StableID

    private let ids: [StableID]
    private let positions: [StableID: Int]
    /// Each node's immediate dominator, or -1 for the root and for nodes outside the tree.
    private let parents: [Int]
    private let childLists: [[Int]]
    /// Each node's depth-first entry and exit times in the tree, or -1 outside it.
    private let entered: [Int]
    private let exited: [Int]

    /// Builds the dominator tree rooted at `entryID`, or the post-dominator tree whose virtual sink is fed by
    /// `exitIDs` and the dead ends. `entryID` also orders the search that connects non-exiting loops to the sink.
    public init(_ index: FlowGraphIndex, entryID: StableID, exitIDs: [StableID], direction: Direction) {
        self.init(index, entryID: entryID, exitIDs: exitIDs, direction: direction, connectsEveryNode: true)
    }

    /// With `connectsEveryNode` false, a post-dominator tree is fed only by `exitIDs`, and nodes that cannot reach
    /// one of them stay outside the tree.
    init(
        _ index: FlowGraphIndex,
        entryID: StableID,
        exitIDs: [StableID],
        direction: Direction,
        connectsEveryNode: Bool
    ) {
        self.direction = direction
        let count = index.nodeCount
        let root: Int?
        let successors: [[Int]]
        let predecessors: [[Int]]
        switch direction {
        case .dominators:
            rootID = entryID
            ids = index.nodeIDs
            positions = index.positions
            root = index.position(of: entryID)
            successors = index.successorPositions
            predecessors = index.predecessorPositions
        case .postDominators:
            rootID = Self.virtualSink
            ids = index.nodeIDs + [Self.virtualSink]
            var positions = index.positions
            positions[Self.virtualSink] = count
            self.positions = positions
            root = count
            let fed = Self.sinkFeeders(index, entryID: entryID, exitIDs: exitIDs, connectsEveryNode: connectsEveryNode)
            successors = index.predecessorPositions + [fed]
            var reversed = index.successorPositions
            for node in fed {
                reversed[node].append(count)
            }
            predecessors = reversed + [[]]
        }
        let parents = root
            .map { Self.immediateDominators(root: $0, successors: successors, predecessors: predecessors) }
            ?? [Int](repeating: -1, count: ids.count)
        var children = [[Int]](repeating: [], count: ids.count)
        for node in parents.indices where parents[node] >= 0 {
            children[parents[node]].append(node)
        }
        self.parents = parents
        childLists = children
        (entered, exited) = Self.intervals(root: root, children: children)
    }

    /// The node's immediate dominator: `virtualSink` for a node the sink is fed by, or nil for the root and for
    /// nodes outside the tree.
    public func immediateDominator(of id: StableID) -> StableID? {
        guard let position = positions[id], parents[position] >= 0 else { return nil }
        return ids[parents[position]]
    }

    /// Whether `dominator` dominates `node`, in constant time. Every node in the tree dominates itself.
    public func dominates(_ dominator: StableID, _ node: StableID) -> Bool {
        guard let outer = positions[dominator], let inner = positions[node] else { return false }
        return dominates(position: outer, position: inner)
    }

    /// The nodes `id` immediately dominates, in graph order, with the sink last.
    public func children(of id: StableID) -> [StableID] {
        guard let position = positions[id] else { return [] }
        return childLists[position].map { ids[$0] }
    }

    /// Whether `id` is in the tree.
    public func isReachable(_ id: StableID) -> Bool {
        positions[id].map(isReachable(position:)) ?? false
    }

    // MARK: Positions shared with the index

    /// The sink's position in a post-dominator tree.
    var sinkPosition: Int? {
        direction == .postDominators ? ids.count - 1 : nil
    }

    func parent(ofPosition position: Int) -> Int? {
        parents[position] >= 0 ? parents[position] : nil
    }

    func isReachable(position: Int) -> Bool {
        entered[position] >= 0
    }

    func dominates(position outer: Int, position inner: Int) -> Bool {
        entered[outer] >= 0 && entered[inner] >= 0 && entered[outer] <= entered[inner] && exited[inner] <= exited[outer]
    }

    // MARK: Construction

    /// The nodes the virtual sink is fed by, in graph order.
    private static func sinkFeeders(
        _ index: FlowGraphIndex,
        entryID: StableID,
        exitIDs: [StableID],
        connectsEveryNode: Bool
    ) -> [Int] {
        let count = index.nodeCount
        var fed = [Bool](repeating: false, count: count)
        for id in exitIDs {
            if let position = index.position(of: id) {
                fed[position] = true
            }
        }
        if connectsEveryNode {
            for node in 0 ..< count where index.successorPositions[node].isEmpty {
                fed[node] = true
            }
            var reaches = [Bool](repeating: false, count: count)
            GraphTraversal.mark(
                from: (0 ..< count).filter { fed[$0] },
                successors: index.predecessorPositions,
                visited: &reaches
            )
            if reaches.contains(false) {
                let roots = (index.position(of: entryID).map { [$0] } ?? []) + Array(0 ..< count)
                for node in GraphTraversal.postorder(from: roots, successors: index.successorPositions)
                    where !reaches[node]
                {
                    fed[node] = true
                    GraphTraversal.mark(from: [node], successors: index.predecessorPositions, visited: &reaches)
                }
            }
        }
        return (0 ..< count).filter { fed[$0] }
    }

    /// Cooper–Harvey–Kennedy: each node's immediate dominator, or -1 for the root and unreachable nodes.
    private static func immediateDominators(root: Int, successors: [[Int]], predecessors: [[Int]]) -> [Int] {
        let order = GraphTraversal.reversePostorder(from: [root], successors: successors)
        var rank = [Int](repeating: -1, count: successors.count)
        for (position, node) in order.enumerated() {
            rank[node] = position
        }
        var dominator = [Int](repeating: -1, count: successors.count)
        dominator[root] = root
        func intersect(_ first: Int, _ second: Int) -> Int {
            var left = first
            var right = second
            while left != right {
                while rank[left] > rank[right] {
                    left = dominator[left]
                }
                while rank[right] > rank[left] {
                    right = dominator[right]
                }
            }
            return left
        }
        var changed = true
        while changed {
            changed = false
            for node in order.dropFirst() {
                var candidate = -1
                for predecessor in predecessors[node] where dominator[predecessor] >= 0 {
                    candidate = candidate < 0 ? predecessor : intersect(predecessor, candidate)
                }
                if candidate != dominator[node] {
                    dominator[node] = candidate
                    changed = true
                }
            }
        }
        dominator[root] = -1
        return dominator
    }

    /// Depth-first entry and exit times of every node in the tree, or -1 for nodes outside it.
    private static func intervals(root: Int?, children: [[Int]]) -> ([Int], [Int]) {
        var entered = [Int](repeating: -1, count: children.count)
        var exited = [Int](repeating: -1, count: children.count)
        guard let root else { return (entered, exited) }
        var clock = 0
        var stack: [(node: Int, next: Int)] = [(root, 0)]
        entered[root] = clock
        while let top = stack.last {
            if top.next < children[top.node].count {
                stack[stack.count - 1].next += 1
                let child = children[top.node][top.next]
                clock += 1
                entered[child] = clock
                stack.append((child, 0))
            } else {
                clock += 1
                exited[top.node] = clock
                stack.removeLast()
            }
        }
        return (entered, exited)
    }
}
