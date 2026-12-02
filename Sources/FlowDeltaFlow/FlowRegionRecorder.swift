import FlowDeltaCore
import FlowDeltaParse

/// Records the region each compound statement lowers to while a builder lowers it.
///
/// A builder calls ``begin(_:owner:firstNode:)`` before lowering an `if`, `guard`, loop, `switch`, `do` or `try`
/// statement and ``end(nextNode:)`` after, passing how many nodes it had appended so far. The region's nodes are the
/// ones appended in between: the statement's header and body nodes, its synthesized joins and dispatchers, and the
/// `defer` or `finally` copies its early exits run. Its owner is the statement's syntax ID; its entry is the first
/// node, in append order, that an edge from outside the region enters (the decision node of an `if`, `guard`, loop
/// or `switch`, and the first body node of a `repeat`, `do … while`, `do` or `try`), or the first node when nothing
/// enters it; its parent is the innermost enclosing statement that recorded a region. Its continuation and early
/// exits are what ``FlowRegionAnalysis/shape(of:entry:in:)`` gives those nodes in the finished graph. A statement
/// that lowers to no nodes records no region. IDs derive from the entity, the owner and the kind, so one statement
/// records at most one region of a kind.
struct FlowRegionRecorder {
    private struct Frame {
        let kind: FlowRegionKind
        let ownerSyntaxID: StableID
        let parent: Int?
        let firstNode: Int
        var nextNode: Int
    }

    private var frames: [Frame] = []
    private var openFrames: [Int] = []

    /// The kind of region a Swift statement lowers to, or nil when it is not a compound statement.
    static func swiftKind(of statement: SyntaxNode) -> FlowRegionKind? {
        switch statement.kind {
        case "if_statement": .if
        case "guard_statement": .guard
        case "switch_statement": .switch
        case "for_statement", "while_statement", "repeat_while_statement": .loop
        case "do_statement": statement.children.contains { $0.kind == "catch_block" } ? .try : .do
        default: nil
        }
    }

    /// The kind of region a TypeScript, JavaScript, Python or Go statement lowers to, or nil when it is not compound.
    static func kind(of statement: SyntaxNode, profile: LanguageProfile) -> FlowRegionKind? {
        if profile.conditionKinds.contains(statement.kind) {
            return .if
        }
        if profile.loopKinds.contains(statement.kind) {
            return .loop
        }
        if profile.switchKinds.contains(statement.kind) {
            return .switch
        }
        return profile.tryKinds.contains(statement.kind) ? .try : nil
    }

    mutating func begin(_ kind: FlowRegionKind, owner: SyntaxNode, firstNode: Int) {
        frames.append(Frame(
            kind: kind,
            ownerSyntaxID: owner.id,
            parent: openFrames.last,
            firstNode: firstNode,
            nextNode: firstNode
        ))
        openFrames.append(frames.count - 1)
    }

    /// Closes the innermost open region, whose nodes end before `nextNode`.
    mutating func end(nextNode: Int) {
        guard let frame = openFrames.popLast() else { return }
        frames[frame].nextNode = nextNode
    }

    /// `graph` with the recorded regions, which are empty rather than nil when it has no compound statements. `nodes`
    /// are the builder's nodes in append order.
    func recording(into graph: ControlFlowGraph, nodes: [FlowNode]) -> ControlFlowGraph {
        ControlFlowGraph(
            entityID: graph.entityID,
            nodes: graph.nodes,
            edges: graph.edges,
            entryID: graph.entryID,
            exitID: graph.exitID,
            errorExitID: graph.errorExitID,
            regions: regions(of: nodes, in: graph)
        )
    }

    /// The recorded regions, sorted by ID. `nodes` are the builder's nodes in append order, and `graph` is the
    /// finished graph they belong to.
    func regions(of nodes: [FlowNode], in graph: ControlFlowGraph) -> [FlowRegion] {
        let index = FlowGraphIndex(graph)
        let sources = Dictionary(grouping: graph.edges.filter { $0.kind != .dataDependency }, by: \.target)
            .mapValues { $0.map(\.source) }
        var regionIDs = [StableID?](repeating: nil, count: frames.count)
        var regions: [FlowRegion] = []
        var seen: Set<StableID> = []
        for (position, frame) in frames.enumerated() where frame.firstNode < frame.nextNode {
            let members = nodes[frame.firstNode ..< frame.nextNode].map(\.id)
            let memberSet = Set(members)
            let entry = members.first { member in
                sources[member, default: []].contains { !memberSet.contains($0) }
            } ?? members[0]
            let id = StableID(
                namespace: "flow-region",
                components: [graph.entityID.rawValue, frame.ownerSyntaxID.rawValue, frame.kind.rawValue]
            )
            guard seen.insert(id).inserted else { continue }
            regionIDs[position] = id
            let shape = FlowRegionAnalysis.shape(of: memberSet, entry: entry, in: index)
            regions.append(FlowRegion(
                id: id,
                kind: frame.kind,
                ownerSyntaxID: frame.ownerSyntaxID,
                entryID: entry,
                nodeIDs: members,
                parentID: enclosingRegion(of: frame, in: regionIDs),
                continuationID: shape.continuationID,
                earlyExitEdgeIDs: shape.earlyExitEdgeIDs
            ))
        }
        return regions.sorted { $0.id < $1.id }
    }

    /// The innermost enclosing frame that recorded a region; frames begin before the frames inside them.
    private func enclosingRegion(of frame: Frame, in regionIDs: [StableID?]) -> StableID? {
        var parent = frame.parent
        while let position = parent {
            if let id = regionIDs[position] {
                return id
            }
            parent = frames[position].parent
        }
        return nil
    }
}
