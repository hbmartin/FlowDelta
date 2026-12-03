/// What a review draws on a graph node besides its label. The delta state comes first; each overlay (coverage,
/// collapsed regions) adds what it knows, so the renderer reads one value per node.
public struct FlowNodeDecoration: Hashable, Sendable {
    /// The node's delta state, or nil for a node of a plain graph.
    public var state: DeltaState?
    /// How the node was paired with its counterpart, when it was paired.
    public var confidence: MatchConfidence?
    /// Test coverage of the node's target lines, when the review has coverage.
    public var coverage: CoverageStatus?
    /// How many nodes a summary node stands for, when it replaces a collapsed region.
    public var summaryCount: Int?
    /// The construct a summary node stands for, such as "for loop", when it replaces a collapsed region. Added in 0.4.
    public var summaryConstruct: String?

    public init(
        state: DeltaState? = nil,
        confidence: MatchConfidence? = nil,
        coverage: CoverageStatus? = nil,
        summaryCount: Int? = nil,
        summaryConstruct: String? = nil
    ) {
        self.state = state
        self.confidence = confidence
        self.coverage = coverage
        self.summaryCount = summaryCount
        self.summaryConstruct = summaryConstruct
    }

    /// One decoration per node delta, carrying its state and pairing confidence.
    public static func decorations(for function: FunctionFlowDelta) -> [StableID: FlowNodeDecoration] {
        Dictionary(function.nodes.map { node in
            (node.id, FlowNodeDecoration(state: node.state, confidence: node.confidence))
        }, uniquingKeysWith: { first, _ in first })
    }
}
