import Foundation

public enum FlowNodeKind: String, Codable, CaseIterable, Sendable {
    case entry
    case exit
    case errorExit
    case basicBlock
    case condition
    case switchCase
    case deferBlock
    case catchBlock
}

/// Why a builder made a node that stands for no statement of its own, such as the join after a loop.
public struct FlowNodeSynthesis: Codable, Hashable, Sendable {
    /// The builder's name for the node's job, such as `loop-exit` or `catch-dispatch` (see
    /// `FlowNodeSynthesis+Roles.swift`).
    public let role: String
    /// The statement the node was made for.
    public let ownerSyntaxID: StableID

    public init(role: String, ownerSyntaxID: StableID) {
        self.role = role
        self.ownerSyntaxID = ownerSyntaxID
    }
}

public struct FlowNode: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let kind: FlowNodeKind
    public let label: String
    public let sourceRanges: [SourceRange]
    public let syntaxIDs: [StableID]
    public let sourceOrder: Int
    /// How a builder synthesized this node, or nil for a statement, an entry or an exit. Absent before 0.4.
    public let synthesis: FlowNodeSynthesis?

    public init(
        id: StableID,
        kind: FlowNodeKind,
        label: String,
        sourceRanges: [SourceRange] = [],
        syntaxIDs: [StableID] = [],
        sourceOrder: Int,
        synthesis: FlowNodeSynthesis? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.sourceRanges = sourceRanges
        self.syntaxIDs = syntaxIDs
        self.sourceOrder = sourceOrder
        self.synthesis = synthesis
    }

    /// Whether the node is the function's entry, exit or error exit.
    public var isSynthetic: Bool {
        kind == .entry || kind == .exit || kind == .errorExit
    }

    /// Whether the node holds no statement of its own: an entry, an exit or a builder-synthesized node.
    public var isStructural: Bool {
        isSynthetic || synthesis != nil
    }
}

public enum FlowEdgeKind: String, Codable, CaseIterable, Sendable {
    case `fallthrough`
    case conditionTrue
    case conditionFalse
    case switchCase
    case loopBack
    case breakFlow
    case continueFlow
    case returnFlow
    case throwFlow
    case deferredFlow
    case catchFlow
    case dataDependency
}

public struct FlowEdge: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let source: StableID
    public let target: StableID
    public let kind: FlowEdgeKind
    public let label: String?

    public init(
        id: StableID? = nil,
        source: StableID,
        target: StableID,
        kind: FlowEdgeKind,
        label: String? = nil
    ) {
        self.id = id ?? StableID(
            namespace: "edge",
            components: [source.rawValue, target.rawValue, kind.rawValue, label ?? ""]
        )
        self.source = source
        self.target = target
        self.kind = kind
        self.label = label
    }
}

/// The kind of compound statement a flow region stands for.
public enum FlowRegionKind: String, Codable, CaseIterable, Sendable {
    case `if`
    case loop
    case `switch`
    case `try`
    case `do`
    case `guard`
    case other
}

/// The nodes one compound statement lowered to, entered through a single node.
public struct FlowRegion: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let kind: FlowRegionKind
    /// The compound statement the region was lowered from.
    public let ownerSyntaxID: StableID
    /// The node control enters the region through.
    public let entryID: StableID
    /// Every node in the region, including the entry, sorted by ID.
    public let nodeIDs: [StableID]
    /// The innermost region that contains this one, or nil at the top level.
    public let parentID: StableID?
    /// Where control goes when the region completes normally, or nil when it never does.
    public let continuationID: StableID?
    /// Edges that leave the region for somewhere other than the continuation, sorted by ID.
    public let earlyExitEdgeIDs: [StableID]

    public init(
        id: StableID,
        kind: FlowRegionKind,
        ownerSyntaxID: StableID,
        entryID: StableID,
        nodeIDs: [StableID],
        parentID: StableID? = nil,
        continuationID: StableID? = nil,
        earlyExitEdgeIDs: [StableID] = []
    ) {
        self.id = id
        self.kind = kind
        self.ownerSyntaxID = ownerSyntaxID
        self.entryID = entryID
        self.nodeIDs = nodeIDs.sorted()
        self.parentID = parentID
        self.continuationID = continuationID
        self.earlyExitEdgeIDs = earlyExitEdgeIDs.sorted()
    }
}

public struct ControlFlowGraph: Codable, Hashable, Sendable {
    public let entityID: StableID
    public let nodes: [FlowNode]
    public let edges: [FlowEdge]
    public let entryID: StableID
    public let exitID: StableID
    public let errorExitID: StableID
    /// The compound-statement regions the builder recorded, sorted by ID, or nil when it recorded none (before 0.4).
    public let regions: [FlowRegion]?

    public init(
        entityID: StableID,
        nodes: [FlowNode],
        edges: [FlowEdge],
        entryID: StableID,
        exitID: StableID,
        errorExitID: StableID,
        regions: [FlowRegion]? = nil
    ) {
        self.entityID = entityID
        self.nodes = nodes.sorted { ($0.sourceOrder, $0.id) < ($1.sourceOrder, $1.id) }
        self.edges = edges
            .sorted { ($0.source, $0.target, $0.kind.rawValue) < ($1.source, $1.target, $1.kind.rawValue) }
        self.entryID = entryID
        self.exitID = exitID
        self.errorExitID = errorExitID
        self.regions = regions?.sorted { $0.id < $1.id }
    }

    public func node(id: StableID) -> FlowNode? {
        nodes.first { $0.id == id }
    }

    public func outgoing(from id: StableID) -> [FlowEdge] {
        edges.filter { $0.source == id }
    }

    public func incoming(to id: StableID) -> [FlowEdge] {
        edges.filter { $0.target == id }
    }
}
