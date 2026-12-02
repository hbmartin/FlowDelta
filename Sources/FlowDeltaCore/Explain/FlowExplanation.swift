/// Why one node or function is in a revision's flow delta. It is a document of its own, written beside a
/// `RevisionFlowDeltaReport` rather than inside it; `FlowExplainer` makes it.
///
/// Lines are 0-based, as `SourceLocation.line` counts them; renderers add 1. States, causes, slices and walkthrough
/// steps are as the `noise` policy shows the delta; `FlowNodeExplanation.visibility` shows the node under every
/// policy.
public struct FlowExplanation: Codable, Hashable, Sendable {
    /// The version new documents write to `schemaVersion`.
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let base: RevisionIdentity
    public let target: RevisionIdentity
    /// What was asked.
    public let query: FlowExplainQuery
    /// The noise policy the explanation shows the delta under.
    public let noise: FlowNoisePolicy
    /// The function the query resolved to, or the function that holds the node.
    public let function: FlowFunctionExplanation
    /// The node the query resolved to, or nil when it named a function, or a line no node covers.
    public let node: FlowNodeExplanation?
    /// The side a location query's line was read on, which is the base when the query asked for it or no target
    /// callable covers the line; nil for node and function queries.
    public let side: FlowExplainSide?

    public init(
        base: RevisionIdentity,
        target: RevisionIdentity,
        query: FlowExplainQuery,
        noise: FlowNoisePolicy,
        function: FlowFunctionExplanation,
        node: FlowNodeExplanation? = nil,
        side: FlowExplainSide? = nil,
        schemaVersion: Int = FlowExplanation.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.base = base
        self.target = target
        self.query = query
        self.noise = noise
        self.function = function
        self.node = node
        self.side = side
    }
}

/// What changed in one function delta, and the changes that affect the most of its nodes.
public struct FlowFunctionExplanation: Codable, Hashable, Sendable {
    /// The function delta's ID.
    public let id: StableID
    /// The function delta's display name.
    public let name: String
    /// The repository-relative path of the function's file.
    public let path: String
    public let change: FlowExplainEntityChange
    public let classifications: [FlowChangeClassification]
    /// How many of the function's nodes are in each state.
    public let counts: FlowExplainStateCounts
    /// How many modified nodes the noise policy shows as retained.
    public let hiddenNodeCount: Int
    /// The nodes that affect others, those affecting the most nodes first, then in reading order; at most
    /// `FlowExplainOptions.maximumTriggers`.
    public let triggers: [FlowExplainTrigger]
    /// How many nodes affect others, including any `triggers` leaves out.
    public let triggerCount: Int
    /// The concern group that holds the function, when the report groups its changes.
    public let concern: FlowExplainConcern?

    /// `triggerCount` defaults to the number of `triggers`.
    public init(
        id: StableID,
        name: String,
        path: String,
        change: FlowExplainEntityChange,
        classifications: [FlowChangeClassification] = [],
        counts: FlowExplainStateCounts,
        hiddenNodeCount: Int = 0,
        triggers: [FlowExplainTrigger] = [],
        triggerCount: Int? = nil,
        concern: FlowExplainConcern? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.change = change
        self.classifications = classifications
        self.counts = counts
        self.hiddenNodeCount = hiddenNodeCount
        self.triggers = triggers
        self.triggerCount = triggerCount ?? triggers.count
        self.concern = concern
    }
}

/// Why one node is in the delta: its state and how it matched, the noise policies that hide it, the changes it
/// traces back to, and where it lies in slices, coverage, changed paths and the walkthrough.
public struct FlowNodeExplanation: Codable, Hashable, Sendable {
    /// The node delta's ID.
    public let id: StableID
    public let kind: FlowNodeKind
    /// The node's label in the new graph, or in the old graph for a removed node.
    public let label: String
    /// The node's label in the old graph, when the node is in both graphs and its label changed.
    public let oldLabel: String?
    public let oldNodeID: StableID?
    public let newNodeID: StableID?
    /// The 0-based line the node starts on in the base, or nil without an old node or source ranges.
    public let oldLine: Int?
    /// The 0-based line the node starts on in the target, or nil without a new node or source ranges.
    public let newLine: Int?
    /// The node's state as the noise policy shows it.
    public let state: DeltaState
    /// The node's state in the report, before any noise is hidden.
    public let reportedState: DeltaState
    /// How the node was paired with its counterpart, when it was paired.
    public let confidence: MatchConfidence?
    /// Why the node's change may not matter, or nil for a real change.
    public let noise: FlowNoiseLevel?
    /// The node under each noise policy, in `FlowNoisePolicy.allCases` order.
    public let visibility: [FlowExplainVisibility]
    /// The changes the node traces back to, through each trigger's own causes; see `FlowExplainCause`.
    public let causes: [FlowExplainCause]
    /// Whether some chain reached `FlowExplainOptions.maximumDepth` before its trigger's causes.
    public let causesTruncated: Bool
    /// The nodes that name this node as a trigger, in reading order.
    public let affectedNodes: [FlowExplainNodeReference]
    /// The nodes the node can influence through control and data edges, as `FunctionFlowDelta.forwardSlice`
    /// finds them.
    public let forwardSlice: FlowExplainSlice
    /// The nodes that can influence the node, as `FunctionFlowDelta.backwardSlice` finds them.
    public let backwardSlice: FlowExplainSlice
    /// The node's test coverage, when the explainer has a coverage report and the node is in the target.
    public let coverage: FlowExplainNodeCoverage?
    /// The changed paths through the node, when the explainer has a path report.
    public let paths: FlowExplainPaths?
    /// The function's walkthrough steps that highlight the node or change something that affects it, in
    /// walkthrough order.
    public let steps: [FlowExplainStep]

    public init(
        id: StableID,
        kind: FlowNodeKind,
        label: String,
        oldLabel: String? = nil,
        oldNodeID: StableID? = nil,
        newNodeID: StableID? = nil,
        oldLine: Int? = nil,
        newLine: Int? = nil,
        state: DeltaState,
        reportedState: DeltaState,
        confidence: MatchConfidence? = nil,
        noise: FlowNoiseLevel? = nil,
        visibility: [FlowExplainVisibility] = [],
        causes: [FlowExplainCause] = [],
        causesTruncated: Bool = false,
        affectedNodes: [FlowExplainNodeReference] = [],
        forwardSlice: FlowExplainSlice,
        backwardSlice: FlowExplainSlice,
        coverage: FlowExplainNodeCoverage? = nil,
        paths: FlowExplainPaths? = nil,
        steps: [FlowExplainStep] = []
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.oldLabel = oldLabel
        self.oldNodeID = oldNodeID
        self.newNodeID = newNodeID
        self.oldLine = oldLine
        self.newLine = newLine
        self.state = state
        self.reportedState = reportedState
        self.confidence = confidence
        self.noise = noise
        self.visibility = visibility
        self.causes = causes
        self.causesTruncated = causesTruncated
        self.affectedNodes = affectedNodes
        self.forwardSlice = forwardSlice
        self.backwardSlice = backwardSlice
        self.coverage = coverage
        self.paths = paths
        self.steps = steps
    }
}
