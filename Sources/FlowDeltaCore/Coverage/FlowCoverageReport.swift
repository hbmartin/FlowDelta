/// Which of a revision's changed flow nodes its tests ran. It is a document of its own, written beside a
/// `RevisionFlowDeltaReport` rather than inside it.
///
/// Lines are 0-based, as `SourceLocation.line` counts them; renderers add 1.
public struct FlowCoverageReport: Codable, Hashable, Sendable {
    public let base: RevisionIdentity
    public let target: RevisionIdentity
    /// The noise policy whose hidden changes the coverage left out.
    public let noise: FlowNoisePolicy
    /// The changed files coverage was found for and applied to, sorted by path. A file whose coverage is stale (a
    /// line past the end of the target text, or a revision, source digest or line checksum other than the target's)
    /// is left out and has a `staleFile` diagnostic instead.
    public let files: [CoveragePathMatch]
    /// Each function delta with a changed node on the target side, in report order.
    public let functions: [FunctionCoverage]
    /// Every uncovered or partially covered changed node, sorted by path, line and node ID.
    public let untestedChanges: [UntestedChange]
    /// Files whose coverage was missing, ambiguous or stale, sorted by path and ID.
    public let diagnostics: [CoverageDiagnostic]

    /// Sorts `files` and `diagnostics` and collects `untestedChanges` from `functions`.
    public init(
        base: RevisionIdentity,
        target: RevisionIdentity,
        noise: FlowNoisePolicy = .showAll,
        files: [CoveragePathMatch] = [],
        functions: [FunctionCoverage],
        diagnostics: [CoverageDiagnostic] = []
    ) {
        self.base = base
        self.target = target
        self.noise = noise
        self.files = files.sorted { lhs, rhs in
            lhs.path == rhs.path ? lhs.coveragePaths.lexicographicallyPrecedes(rhs.coveragePaths) : lhs.path < rhs.path
        }
        self.functions = functions
        untestedChanges = functions.flatMap { function in
            function.nodes.filter(\.status.isUntested).map {
                UntestedChange(functionID: function.id, functionName: function.name, path: function.path, node: $0)
            }
        }.sorted { ($0.path, $0.line, $0.node.id) < ($1.path, $1.line, $1.node.id) }
        self.diagnostics = diagnostics.sorted { ($0.path, $0.id) < ($1.path, $1.id) }
    }

    /// How many changed nodes could hold tested code: every changed node that is not `notApplicable`.
    public var changedNodeCount: Int {
        functions.reduce(0) { $0 + $1.nodes.count { $0.status != .notApplicable } }
    }

    /// How many changed nodes have `status`.
    public func count(of status: CoverageStatus) -> Int {
        functions.reduce(0) { $0 + $1.nodes.count { $0.status == status } }
    }
}

/// The changed nodes of one function delta and their coverage.
public struct FunctionCoverage: Codable, Hashable, Sendable, Identifiable {
    /// The function delta's ID.
    public let id: StableID
    /// The function delta's display name.
    public let name: String
    /// The repository-relative target path.
    public let path: String
    /// The entity's ID, which distinguishes overloads sharing a function delta ID. Nil in older reports.
    public let entityID: StableID?
    /// The added, modified and affected nodes, sorted by line (nodes without one last) and ID.
    public let nodes: [NodeCoverage]

    public init(id: StableID, name: String, path: String, nodes: [NodeCoverage]) {
        self.init(id: id, name: name, path: path, nodes: nodes, entityID: nil)
    }

    init(id: StableID, name: String, path: String, nodes: [NodeCoverage], entityID: StableID?) {
        self.id = id
        self.name = name
        self.path = path
        self.entityID = entityID
        self.nodes = nodes.sorted { ($0.line ?? Int.max, $0.id) < ($1.line ?? Int.max, $1.id) }
    }

    /// The status of the changed node whose delta ID is `id`, or nil when the node did not change.
    public func status(ofNode id: StableID) -> CoverageStatus? {
        nodes.first { $0.id == id }?.status
    }
}

/// The coverage of one changed node.
public struct NodeCoverage: Codable, Hashable, Sendable, Identifiable {
    /// The `FlowNodeDelta` ID, as review overlays key nodes.
    public let id: StableID
    /// Added, modified or affected.
    public let state: DeltaState
    public let status: CoverageStatus
    /// The target node's label.
    public let label: String
    /// The 0-based line the target node starts on, or nil without source ranges.
    public let line: Int?

    public init(id: StableID, state: DeltaState, status: CoverageStatus, label: String, line: Int?) {
        self.id = id
        self.state = state
        self.status = status
        self.label = label
        self.line = line
    }
}

/// A changed node the tests did not run, or ran only in part.
public struct UntestedChange: Codable, Hashable, Sendable {
    public let functionID: StableID
    public let functionName: String
    /// The repository-relative target path.
    public let path: String
    public let node: NodeCoverage

    public init(functionID: StableID, functionName: String, path: String, node: NodeCoverage) {
        self.functionID = functionID
        self.functionName = functionName
        self.path = path
        self.node = node
    }

    /// The 0-based line the node starts on.
    public var line: Int {
        node.line ?? 0
    }
}
