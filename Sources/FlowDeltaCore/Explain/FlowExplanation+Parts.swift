/// A function's entity change, without the syntax trees `EntityChange` carries.
public struct FlowExplainEntityChange: Codable, Hashable, Sendable {
    public let kind: EntityChangeKind
    /// The kind of declaration, from the target side, or the base side for a removal.
    public let entityKind: EntityKind
    /// How the base and target declarations were matched, when they were.
    public let confidence: MatchConfidence?
    /// The base declaration's qualified name.
    public let oldName: String?
    /// The target declaration's qualified name.
    public let newName: String?
    public let oldPath: String?
    public let newPath: String?
    /// The 0-based line the base declaration starts on.
    public let oldLine: Int?
    /// The 0-based line the target declaration starts on.
    public let newLine: Int?

    public init(
        kind: EntityChangeKind,
        entityKind: EntityKind,
        confidence: MatchConfidence? = nil,
        oldName: String? = nil,
        newName: String? = nil,
        oldPath: String? = nil,
        newPath: String? = nil,
        oldLine: Int? = nil,
        newLine: Int? = nil
    ) {
        self.kind = kind
        self.entityKind = entityKind
        self.confidence = confidence
        self.oldName = oldName
        self.newName = newName
        self.oldPath = oldPath
        self.newPath = newPath
        self.oldLine = oldLine
        self.newLine = newLine
    }
}

/// How many of a function's nodes are in each state.
public struct FlowExplainStateCounts: Codable, Hashable, Sendable {
    public let added: Int
    public let removed: Int
    public let modified: Int
    public let affected: Int
    public let retained: Int

    public init(added: Int, removed: Int, modified: Int, affected: Int, retained: Int) {
        self.added = added
        self.removed = removed
        self.modified = modified
        self.affected = affected
        self.retained = retained
    }

    /// The counts of `states`, one per node.
    public init(_ states: some Sequence<DeltaState>) {
        let states = Array(states)
        self.init(
            added: states.count { $0 == .added },
            removed: states.count { $0 == .removed },
            modified: states.count { $0 == .modified },
            affected: states.count { $0 == .affected },
            retained: states.count { $0 == .retained }
        )
    }

    public func count(of state: DeltaState) -> Int {
        switch state {
        case .added: added
        case .removed: removed
        case .modified: modified
        case .affected: affected
        case .retained: retained
        }
    }
}

/// A node whose change affects other nodes of its function.
public struct FlowExplainTrigger: Codable, Hashable, Sendable {
    /// The node delta's ID.
    public let nodeID: StableID
    /// The node's label, or nil when the function has no node with this ID.
    public let label: String?
    /// The node's state as the noise policy shows it, or nil when the function has no node with this ID.
    public let state: DeltaState?
    public let newLine: Int?
    public let oldLine: Int?
    /// How many nodes name the trigger in their causality.
    public let affectedCount: Int
    /// How those nodes depend on it, sorted.
    public let bases: [AffectedBasis]

    public init(
        nodeID: StableID,
        label: String? = nil,
        state: DeltaState? = nil,
        newLine: Int? = nil,
        oldLine: Int? = nil,
        affectedCount: Int,
        bases: [AffectedBasis]
    ) {
        self.nodeID = nodeID
        self.label = label
        self.state = state
        self.newLine = newLine
        self.oldLine = oldLine
        self.affectedCount = affectedCount
        self.bases = bases
    }
}

/// The concern group that holds a function.
public struct FlowExplainConcern: Codable, Hashable, Sendable {
    public let id: StableID
    public let kind: FlowConcernKind
    public let title: String

    public init(id: StableID, kind: FlowConcernKind, title: String) {
        self.id = id
        self.kind = kind
        self.title = title
    }
}

/// What one noise policy shows a node as.
public struct FlowExplainVisibility: Codable, Hashable, Sendable {
    public let policy: FlowNoisePolicy
    /// The state the policy shows. An affected node whose triggers the policy all hides shows as retained.
    public let state: DeltaState
    /// Whether the policy hides the node's own change as noise.
    public let hidden: Bool

    public init(policy: FlowNoisePolicy, state: DeltaState, hidden: Bool) {
        self.policy = policy
        self.state = state
        self.hidden = hidden
    }
}

/// How a cause's chain ends without listing the trigger's own causes.
public enum FlowExplainChainEnd: String, Codable, CaseIterable, Sendable {
    /// The trigger was added, removed or modified, and records no cause of its own: the chain reached a change.
    case changed
    /// The trigger did not change and records no cause of its own; the link itself changed, as a dependency that
    /// was added or removed does.
    case unchanged
    /// The trigger is already on the chain, so following it would loop.
    case cycle
    /// The trigger's causes are listed where it is nearest the node, at another place in the tree.
    case repeated
    /// The chain reached `FlowExplainOptions.maximumDepth` before the trigger's causes.
    case depthLimit
    /// The function has no node with the trigger's ID.
    case missing
}

/// One causality link from a trigger to the node that names it.
public struct FlowExplainLink: Codable, Hashable, Sendable {
    public let basis: AffectedBasis
    /// How the trigger affects the node, when the report records it (0.4 and later).
    public let mechanism: CausalityMechanism?
    /// The name a data dependency is carried by, when the report records it (0.4 and later).
    public let symbol: String?
    public let explanation: String

    public init(
        basis: AffectedBasis,
        mechanism: CausalityMechanism? = nil,
        symbol: String? = nil,
        explanation: String
    ) {
        self.basis = basis
        self.mechanism = mechanism
        self.symbol = symbol
        self.explanation = explanation
    }

    public init(_ link: CausalityLink) {
        self.init(basis: link.basis, mechanism: link.mechanism, symbol: link.symbol, explanation: link.explanation)
    }
}

/// A trigger of a node (or of another cause), with the links that name it and the trigger's own causes.
///
/// A trigger's causes are listed once, at its occurrence nearest the explained node; other occurrences end as
/// `repeated`. Children are sorted by the trigger's reading order in the function, then by ID.
public struct FlowExplainCause: Codable, Hashable, Sendable {
    /// The trigger's node delta ID.
    public let nodeID: StableID
    /// The trigger's label, or nil when the function has no node with its ID.
    public let label: String?
    /// The trigger's state as the noise policy shows it, or nil when the function has no node with its ID.
    public let state: DeltaState?
    public let newLine: Int?
    public let oldLine: Int?
    /// The links from the trigger to the node above it, sorted by basis, mechanism, symbol and explanation.
    public let links: [FlowExplainLink]
    /// Why the chain stops here, or nil when `causes` lists the trigger's causes.
    public let end: FlowExplainChainEnd?
    /// The trigger's own causes.
    public let causes: [FlowExplainCause]

    public init(
        nodeID: StableID,
        label: String? = nil,
        state: DeltaState? = nil,
        newLine: Int? = nil,
        oldLine: Int? = nil,
        links: [FlowExplainLink],
        end: FlowExplainChainEnd? = nil,
        causes: [FlowExplainCause] = []
    ) {
        self.nodeID = nodeID
        self.label = label
        self.state = state
        self.newLine = newLine
        self.oldLine = oldLine
        self.links = links
        self.end = end
        self.causes = causes
    }
}

/// A node an explanation lists, with what a reader needs to find it.
public struct FlowExplainNodeReference: Codable, Hashable, Sendable {
    /// The node delta's ID.
    public let id: StableID
    /// The node's label in the new graph, or in the old graph for a removed node.
    public let label: String
    /// The node's state as the noise policy shows it.
    public let state: DeltaState
    public let newLine: Int?
    public let oldLine: Int?

    public init(id: StableID, label: String, state: DeltaState, newLine: Int? = nil, oldLine: Int? = nil) {
        self.id = id
        self.label = label
        self.state = state
        self.newLine = newLine
        self.oldLine = oldLine
    }
}

/// A node's forward or backward slice.
public struct FlowExplainSlice: Codable, Hashable, Sendable {
    /// How many nodes the slice holds, the node itself included.
    public let nodeCount: Int
    /// The added, removed and modified nodes in the slice other than the node itself, in reading order.
    public let changedNodes: [FlowExplainNodeReference]

    public init(nodeCount: Int, changedNodes: [FlowExplainNodeReference]) {
        self.nodeCount = nodeCount
        self.changedNodes = changedNodes
    }
}

/// A node's test coverage.
public struct FlowExplainNodeCoverage: Codable, Hashable, Sendable {
    /// The coverage report's status for a changed node. An unchanged node gets its status from the coverage
    /// records when the explainer has them, and is `unknown` otherwise; a structural node is `notApplicable`.
    public let status: CoverageStatus
    /// The node's own 0-based target lines that the tests did not run fully, ascending, as
    /// `CoverageLineIndex.status(of:within:)` counts a node's lines. Nil without coverage records for the file.
    public let untestedLines: [Int]?
    /// Why the coverage is `unknown`: the message of the coverage report's diagnostic for the node's target file,
    /// which no coverage matched, several matched, or whose coverage is stale. Nil for any other status, or when the
    /// report has no diagnostic for the file, as when coverage matched but instruments none of the node's lines.
    public let reason: String?

    public init(status: CoverageStatus, untestedLines: [Int]? = nil, reason: String? = nil) {
        self.status = status
        self.untestedLines = untestedLines
        self.reason = reason
    }
}

/// The changed paths that pass through a node.
public struct FlowExplainPaths: Codable, Hashable, Sendable {
    /// The path changes whose steps include the node, in the path report's order.
    public let changes: [FlowExplainPathChange]
    /// Whether the function's path delta left changes out, so some may pass the node unlisted.
    public let truncated: Bool

    public init(changes: [FlowExplainPathChange], truncated: Bool) {
        self.changes = changes
        self.truncated = truncated
    }
}

/// One changed path through a node.
public struct FlowExplainPathChange: Codable, Hashable, Sendable {
    /// The `FlowPathChange` ID.
    public let id: StableID
    public let kind: FlowPathChangeKind
    /// Whether the old path, the new path or both pass the node.
    public let presence: FlowPathPresence

    public init(id: StableID, kind: FlowPathChangeKind, presence: FlowPathPresence) {
        self.id = id
        self.kind = kind
        self.presence = presence
    }
}

/// How a walkthrough step involves a node.
public enum FlowExplainStepRole: String, Codable, CaseIterable, Sendable {
    /// The step highlights the node's own change.
    case highlighted
    /// The step's change affects the node.
    case affected
}

/// A walkthrough step that involves a node.
public struct FlowExplainStep: Codable, Hashable, Sendable {
    /// The `FlowWalkthroughStep` ID.
    public let id: String
    public let narration: String
    public let role: FlowExplainStepRole

    public init(id: String, narration: String, role: FlowExplainStepRole) {
        self.id = id
        self.narration = narration
        self.role = role
    }
}
