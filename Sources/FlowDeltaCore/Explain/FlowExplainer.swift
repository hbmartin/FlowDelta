/// What an explanation draws on besides the report, and how far it looks.
public struct FlowExplainOptions: Hashable, Sendable {
    /// The default `maximumDepth`.
    public static let defaultMaximumDepth = 8
    /// The deepest `maximumDepth` honors; larger values count as this.
    public static let depthCeiling = 64

    /// The noise policy the explanation shows the delta under.
    public var noise: FlowNoisePolicy
    /// The coverage report for the same revisions, for each node's coverage status.
    public var coverage: FlowCoverageReport?
    /// The coverage records `coverage` was made from, for a node's untested lines and the status of unchanged nodes.
    /// Used only with `coverage`, whose file matches say which records belong to which file.
    public var coverageData: CoverageData?
    /// The path report for the same revisions, made from the report as `noise` filters it.
    public var paths: FlowPathDeltaReport?
    /// The most links a causality chain follows from the node, between 0 and `depthCeiling`.
    public var maximumDepth: Int
    /// The most triggers a function explanation lists.
    public var maximumTriggers: Int

    public init(
        noise: FlowNoisePolicy = .showAll,
        coverage: FlowCoverageReport? = nil,
        coverageData: CoverageData? = nil,
        paths: FlowPathDeltaReport? = nil,
        maximumDepth: Int = FlowExplainOptions.defaultMaximumDepth,
        maximumTriggers: Int = 5
    ) {
        self.noise = noise
        self.coverage = coverage
        self.coverageData = coverageData
        self.paths = paths
        self.maximumDepth = maximumDepth
        self.maximumTriggers = maximumTriggers
    }

    public static let `default` = FlowExplainOptions()
}

/// Explains why a node, a function or a line is in a revision's flow delta.
///
/// Pass the report as the analyzer made it, not filtered for noise: the explainer applies `options.noise` itself and
/// also shows what each other policy would hide. An explanation reads only the function delta the query resolves
/// to, so explaining one node costs about as much as filtering and walking through its function.
public struct FlowExplainer: Sendable {
    public let report: RevisionFlowDeltaReport
    public let options: FlowExplainOptions

    public init(report: RevisionFlowDeltaReport, options: FlowExplainOptions = .default) {
        self.report = report
        self.options = options
    }

    /// Explains what `query` names. Throws `FlowExplainError.notFound` when nothing in the report matches and
    /// `FlowExplainError.ambiguous` when several nodes or functions do.
    public func explain(_ query: FlowExplainQuery) throws -> FlowExplanation {
        let target = try resolve(query)
        let context = FlowExplainContext(report: report, options: options, file: target.file, function: target.function)
        return FlowExplanation(
            base: report.base,
            target: report.target,
            query: query,
            noise: options.noise,
            function: context.functionExplanation(),
            node: target.nodeID.map(context.nodeExplanation),
            side: target.side
        )
    }
}

/// What a query resolved to: a function delta in its file, a node delta in it for a node, and for a location, the
/// side its line was read on.
struct FlowExplainTarget {
    let file: FileFlowDelta
    let function: FunctionFlowDelta
    let nodeID: StableID?
    var side: FlowExplainSide?
}

/// One function delta as an explanation reads it, under the explainer's noise policy.
struct FlowExplainContext {
    let report: RevisionFlowDeltaReport
    let options: FlowExplainOptions
    let file: FileFlowDelta
    /// The function delta as the report holds it.
    let function: FunctionFlowDelta
    /// The function delta as the noise policy shows it.
    let shown: FlowNoiseFilterResult
    /// The shown node deltas by ID; the first wins when two share one.
    let nodes: [StableID: FlowNodeDelta]
    /// Each node delta's position in the function's reading order.
    let order: [StableID: Int]

    init(
        report: RevisionFlowDeltaReport,
        options: FlowExplainOptions,
        file: FileFlowDelta,
        function: FunctionFlowDelta
    ) {
        self.report = report
        self.options = options
        self.file = file
        self.function = function
        shown = FlowNoiseFilter.apply(options.noise, to: function)
        nodes = Dictionary(shown.function.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        order = FlowWalkthrough.readingOrder(of: function)
    }

    /// The repository-relative path of the function's target file, or of its file when it has no target side.
    var targetPath: String {
        function.entityChange.new?.path ?? file.path
    }

    /// Sorts IDs by reading order, then ID; nodes outside the reading order come last.
    func inReadingOrder(_ ids: some Sequence<StableID>) -> [StableID] {
        ids.sorted { (order[$0] ?? Int.max, $0) < (order[$1] ?? Int.max, $1) }
    }

    static func startLine(of node: FlowNode?) -> Int? {
        node?.sourceRanges.map(\.start.line).min()
    }

    static func isChange(_ state: DeltaState) -> Bool {
        state == .added || state == .removed || state == .modified
    }

    // MARK: Function

    func functionExplanation() -> FlowFunctionExplanation {
        let change = function.entityChange
        let entity = change.new ?? change.old
        let triggers = triggers()
        return FlowFunctionExplanation(
            id: function.id,
            name: function.displayName,
            path: function.path.isEmpty ? file.path : function.path,
            change: FlowExplainEntityChange(
                kind: change.kind,
                entityKind: entity?.kind ?? .function,
                confidence: change.confidence,
                oldName: change.old?.qualifiedName,
                newName: change.new?.qualifiedName,
                oldPath: change.old?.path,
                newPath: change.new?.path,
                oldLine: change.old?.range.start.line,
                newLine: change.new?.range.start.line
            ),
            classifications: function.classifications,
            counts: FlowExplainStateCounts(shown.function.nodes.map(\.state)),
            hiddenNodeCount: shown.hiddenNodeIDs.count,
            triggers: Array(triggers.prefix(max(0, options.maximumTriggers))),
            triggerCount: triggers.count,
            concern: report.concern(containing: change).map {
                FlowExplainConcern(id: $0.id, kind: $0.kind, title: $0.title)
            }
        )
    }

    /// Every node that affects another, those affecting the most nodes first, then in reading order.
    private func triggers() -> [FlowExplainTrigger] {
        var affected: [StableID: Set<StableID>] = [:]
        var bases: [StableID: Set<AffectedBasis>] = [:]
        for node in shown.function.nodes {
            for link in node.causality {
                affected[link.triggerID, default: []].insert(node.id)
                bases[link.triggerID, default: []].insert(link.basis)
            }
        }
        let ids = inReadingOrder(affected.keys).enumerated().sorted { lhs, rhs in
            let left = affected[lhs.element, default: []].count
            let right = affected[rhs.element, default: []].count
            return left == right ? lhs.offset < rhs.offset : left > right
        }.map(\.element)
        return ids.map { id in
            let node = nodes[id]
            return FlowExplainTrigger(
                nodeID: id,
                label: node.map(Self.label),
                state: node?.state,
                newLine: Self.startLine(of: node?.new),
                oldLine: Self.startLine(of: node?.old),
                affectedCount: affected[id, default: []].count,
                bases: bases[id, default: []].sorted { $0.rawValue < $1.rawValue }
            )
        }
    }

    static func label(of node: FlowNodeDelta) -> String {
        node.new?.label ?? node.old?.label ?? ""
    }
}
