/// The changed paths of one graph, found by a bounded depth-first search.
///
/// The search starts at each segment start a change is reachable from, follows edges by target source order and
/// then edge ID, and enters a node only while a change still lies ahead or has been passed. Every node it enters is
/// kept as a frame that points to the frame it came from, so a path is its last frame and costs no copy.
struct FlowPathSearch {
    /// A node the search entered.
    struct Frame {
        let position: Int
        /// The frame entered before this one, or -1 at a segment start.
        let parent: Int
        /// The edge from the parent frame, or -1 at a segment start.
        let incomingEdge: Int
        /// The latest frame on the way here whose node is a statement, or -1.
        let lastStatement: Int
    }

    /// A path that passes a change.
    struct Path {
        /// The path's position among those this search found.
        let order: Int
        /// The position of the node the path starts at.
        let start: Int
        /// The path's last node, as a frame.
        let lastFrame: Int
        /// The cut edge the path ends with, or -1 when it ends at a node with no way out.
        let cutEdge: Int
        /// The edges taken at the path's decisions, in order.
        let decisions: [Int]
    }

    let graph: FlowPathGraph
    private(set) var frames: [Frame] = []
    private(set) var paths: [Path] = []
    /// How many edges the search followed.
    private(set) var steps = 0
    /// Whether the search stopped at its step budget before finishing.
    private(set) var isExhausted = false

    /// A node on the search's stack and the next of its edges to follow.
    private struct Visit {
        let frame: Int
        var nextEdge: Int
        /// Whether the path to this node passed a change, including the node itself.
        let passed: Bool
        /// How many decisions the path took before reaching this node.
        let depth: Int
    }

    private var stack: [Visit] = []
    private var decisions: [Int] = []
    private var start = -1

    init(graph: FlowPathGraph, budget: Int) {
        self.graph = graph
        for segmentStart in graph.segmentStarts where graph.reachesChange[segmentStart] {
            start = segmentStart
            decisions = []
            enter(segmentStart, parent: -1, edge: -1, passed: graph.changedNodes[segmentStart], depth: 0)
            guard run(budget: budget) else {
                isExhausted = true
                break
            }
        }
        stack = []
        decisions = []
    }

    /// Follows edges until the stack empties, or returns false when the budget runs out first.
    private mutating func run(budget: Int) -> Bool {
        let index = graph.index
        while var visit = stack.popLast() {
            let edges = graph.orderedOutgoing[frames[visit.frame].position]
            guard visit.nextEdge < edges.count else { continue }
            let edge = edges[visit.nextEdge]
            visit.nextEdge += 1
            stack.append(visit)
            guard steps < budget else { return false }
            steps += 1
            decisions.removeSubrange(visit.depth...)
            if graph.recordsBranch[edge] {
                decisions.append(edge)
            }
            let passed = visit.passed || graph.changedEdges[edge]
            if graph.retreating[edge] {
                if passed {
                    paths.append(Path(
                        order: paths.count, start: start, lastFrame: visit.frame, cutEdge: edge, decisions: decisions
                    ))
                }
                continue
            }
            let target = index.edgeTargets[edge]
            let passedTarget = passed || graph.changedNodes[target]
            if passedTarget || graph.reachesChange[target] {
                enter(target, parent: visit.frame, edge: edge, passed: passedTarget, depth: decisions.count)
            }
        }
        return true
    }

    private mutating func enter(_ position: Int, parent: Int, edge: Int, passed: Bool, depth: Int) {
        let lastStatement = graph.structural[position] ? (parent < 0 ? -1 : frames[parent].lastStatement) : frames.count
        frames.append(Frame(position: position, parent: parent, incomingEdge: edge, lastStatement: lastStatement))
        if graph.orderedOutgoing[position].isEmpty {
            if passed {
                paths.append(Path(
                    order: paths.count, start: start, lastFrame: frames.count - 1, cutEdge: -1, decisions: decisions
                ))
            }
            return
        }
        stack.append(Visit(frame: frames.count - 1, nextEdge: 0, passed: passed, depth: depth))
    }

    // MARK: Reading paths

    /// The positions of the path's nodes, from its start.
    func nodes(of path: Path) -> [Int] {
        var nodes: [Int] = []
        var frame = path.lastFrame
        while frame >= 0 {
            nodes.append(frames[frame].position)
            frame = frames[frame].parent
        }
        return nodes.reversed()
    }

    /// The delta IDs of the exact edges taken, including the closing edge of a loop segment.
    func edgeIDs(of path: Path) -> [StableID] {
        var ids = path.cutEdge >= 0 ? [graph.edgeDeltaIDs[path.cutEdge]] : []
        var frame = path.lastFrame
        while frames[frame].incomingEdge >= 0 {
            ids.append(graph.edgeDeltaIDs[frames[frame].incomingEdge])
            frame = frames[frame].parent
        }
        return ids.reversed()
    }

    func lastStatementLabel(of path: Path) -> String? {
        let last = frames[path.lastFrame].lastStatement
        return last < 0 ? nil : graph.labels[frames[last].position]
    }

    /// Where the path ends, with delta IDs.
    func terminal(of path: Path) -> FlowPathTerminal {
        let index = graph.index
        let lastStatementFrame = frames[path.lastFrame].lastStatement
        let lastStatement = lastStatementFrame < 0 ? nil : graph.deltaIDs[frames[lastStatementFrame].position]
        if path.cutEdge >= 0 {
            let header = index.edgeTargets[path.cutEdge]
            return FlowPathTerminal(
                kind: .loopBack,
                headerID: graph.deltaIDs[header],
                headerLabel: index.nodes[header].label,
                lastStatementID: lastStatement
            )
        }
        let last = index.nodeIDs[frames[path.lastFrame].position]
        let kind: FlowPathTerminal.Kind = last == index.exitID ? .exit : last == index.errorExitID ? .errorExit
            : .deadEnd
        return FlowPathTerminal(kind: kind, lastStatementID: lastStatement)
    }

    /// The path's decisions, with delta IDs.
    func signature(of path: Path) -> FlowPathSignature {
        let index = graph.index
        return FlowPathSignature(
            start: graph.deltaIDs[path.start],
            decisions: path.decisions.map { edge in
                FlowPathDecision(
                    nodeID: graph.deltaIDs[index.edgeSources[edge]],
                    branch: FlowPathBranch(kind: index.edges[edge].kind, label: index.edges[edge].label)
                )
            },
            startsAtEntry: index.nodeIDs[path.start] == index.entryID
        )
    }
}
