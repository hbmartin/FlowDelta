import FlowDeltaCore

/// How much of a report JSON output writes.
public enum FlowDeltaJSONDetail: String, Codable, CaseIterable, Sendable {
    /// The whole report: every node and edge, both flow graphs, syntax and sources (``FlowDeltaJSONDocument``).
    case full
    /// The review facts without graphs, syntax or sources (``FlowDeltaJSONSummary``).
    case summary
}

/// Why JSON does not decode as the document asked for, because it was written with the other detail.
public enum FlowDeltaJSONDetailError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The JSON is a summary, which ``FlowDeltaJSONDocument`` cannot read. ``FlowDeltaJSONSummary`` reads it.
    case summary
    /// The JSON is a full report, or not FlowDelta JSON, which ``FlowDeltaJSONSummary`` cannot read.
    case notSummary

    public var description: String {
        switch self {
        case .summary:
            "The JSON is a summary (\"detail\": \"summary\"), which has no flow graphs, syntax or sources."
        case .notSummary:
            "The JSON is not a summary: it does not declare \"detail\": \"summary\"."
        }
    }
}

/// A report's review facts without its graphs, syntax or sources: what `flowdelta --json-detail summary` writes.
///
/// It keeps the revisions, diagnostics and concerns, every entity change without the entity's syntax, and for each
/// function delta its counts, classifications and noise, its changed nodes (ID, kind, label, state, source ranges,
/// noise and causality), its changed control and data edges (both sides of a modified one), and a stub (ID, kind,
/// label and ranges) of each retained node those edges leave or enter, so no edge dangles. It leaves out other
/// retained nodes and edges, the flow and data-flow graphs, edit scripts, syntax trees, sources, diffs and the call
/// graph. States are as the export's noise policy shows them, as in full JSON.
///
/// The top level declares `schemaVersion` and `"detail": "summary"`, records the `noisePolicy` it was written
/// under, and may carry `walkthrough` and `appendices` as full JSON does. ``report`` reads a summary back as a
/// report for the outputs a summary can make.
public struct FlowDeltaJSONSummary: Codable, Hashable, Sendable {
    /// The JSON schema version, shared with ``FlowDeltaJSONDocument``.
    public let schemaVersion: Int
    /// Always ``FlowDeltaJSONDetail/summary``.
    public let detail: FlowDeltaJSONDetail
    public let base: RevisionIdentity
    public let target: RevisionIdentity
    public let files: [File]
    public let diagnostics: [AnalysisDiagnostic]
    public let concerns: [FlowConcern]?
    /// The walkthrough steps, when the export included them.
    public let walkthrough: [FlowWalkthroughStep]?
    /// The JSON of each export appendix by key, as ``FlowDeltaJSONDocument/appendices`` holds them.
    public let appendices: [String: FlowDeltaJSONValue]?
    /// The noise policy applied to the report before it was summarized, or nil when that is not known. Under a
    /// policy other than `show-all` the summary shows hidden noise as unchanged, so it cannot stand for the whole
    /// report. ``FlowDeltaReportExporter/jsonSummary(_:options:appendices:)`` always records it.
    public let noisePolicy: FlowNoisePolicy?

    /// The summary of `report` as it stands; apply a noise policy first to summarize what it shows, and pass it as
    /// `noisePolicy`. Empty appendices are stored as nil.
    public init(
        report: RevisionFlowDeltaReport,
        noisePolicy: FlowNoisePolicy? = nil,
        walkthrough: [FlowWalkthroughStep]? = nil,
        appendices: [String: FlowDeltaJSONValue]? = nil
    ) {
        schemaVersion = FlowDeltaJSONDocument.currentSchemaVersion
        detail = .summary
        self.noisePolicy = noisePolicy
        base = report.base
        target = report.target
        files = report.files.map(File.init)
        diagnostics = report.diagnostics
        concerns = report.concerns
        self.walkthrough = walkthrough
        self.appendices = appendices?.isEmpty == false ? appendices : nil
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case detail
        case base
        case target
        case files
        case diagnostics
        case concerns
        case walkthrough
        case appendices
        case noisePolicy
    }

    /// Throws ``FlowDeltaJSONDetailError/notSummary`` for JSON without `"detail": "summary"`, and
    /// `DecodingError.dataCorrupted` for a `schemaVersion` newer than this build reads or a file with neither path.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard (try? container.decodeIfPresent(FlowDeltaJSONDetail.self, forKey: .detail)) == .summary else {
            throw FlowDeltaJSONDetailError.notSummary
        }
        detail = .summary
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        let current = FlowDeltaJSONDocument.currentSchemaVersion
        if schemaVersion > current {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "The JSON declares schemaVersion \(schemaVersion), but this FlowDelta reads up to "
                    + "schemaVersion \(current)."
            )
        }
        base = try container.decode(RevisionIdentity.self, forKey: .base)
        target = try container.decode(RevisionIdentity.self, forKey: .target)
        files = try container.decode([File].self, forKey: .files)
        if let index = files.firstIndex(where: { $0.oldPath == nil && $0.newPath == nil }) {
            throw DecodingError.dataCorruptedError(
                forKey: .files,
                in: container,
                debugDescription: "File \(index) has neither an oldPath nor a newPath."
            )
        }
        diagnostics = try container.decode([AnalysisDiagnostic].self, forKey: .diagnostics)
        concerns = try container.decodeIfPresent([FlowConcern].self, forKey: .concerns)
        walkthrough = try container.decodeIfPresent([FlowWalkthroughStep].self, forKey: .walkthrough)
        let appendices = try container.decodeIfPresent([String: FlowDeltaJSONValue].self, forKey: .appendices)
        self.appendices = appendices?.isEmpty == false ? appendices : nil
        noisePolicy = try container.decodeIfPresent(FlowNoisePolicy.self, forKey: .noisePolicy)
    }
}

public extension FlowDeltaJSONSummary {
    /// A changed file: its paths, entity changes, function deltas and diagnostics.
    struct File: Codable, Hashable, Sendable {
        /// The path in the base, or nil for a file the target added.
        public let oldPath: String?
        /// The path in the target, or nil for a file the target deleted.
        public let newPath: String?
        public let language: SourceLanguage
        public let entityChanges: [Change]
        public let functions: [Function]
        public let diagnostics: [AnalysisDiagnostic]

        /// The target path, or the base path for a deleted file, as `FileFlowDelta.path` gives it.
        public var path: String {
            newPath ?? oldPath ?? ""
        }

        init(_ file: FileFlowDelta) {
            oldPath = file.comparison.old?.path
            newPath = file.comparison.new?.path
            language = file.comparison.language
            entityChanges = file.entityChanges.map(Change.init)
            functions = file.functionDeltas.map(Function.init)
            diagnostics = file.diagnostics
        }
    }

    /// An entity change, as `EntityChange` without the entities' syntax.
    struct Change: Codable, Hashable, Sendable {
        public let kind: EntityChangeKind
        public let old: Entity?
        public let new: Entity?
        public let confidence: MatchConfidence?

        init(_ change: EntityChange) {
            kind = change.kind
            old = change.old.map(Entity.init)
            new = change.new.map(Entity.init)
            confidence = change.confidence
        }
    }

    /// A declaration, as `SourceEntity` without its body's syntax.
    struct Entity: Codable, Hashable, Sendable {
        public let id: StableID
        public let kind: EntityKind
        public let name: String
        public let qualifiedName: String
        public let path: String
        public let range: SourceRange
        public let parameterNames: [String]?
        public let resultNames: [String]?
        public let declarationHeader: [String]?
        public let containerPath: [String]?

        init(_ entity: SourceEntity) {
            id = entity.id
            kind = entity.kind
            name = entity.name
            qualifiedName = entity.qualifiedName
            path = entity.path
            range = entity.range
            parameterNames = entity.parameterNames
            resultNames = entity.resultNames
            declarationHeader = entity.declarationHeader
            containerPath = entity.containerPath
        }
    }

    /// How many of a function's nodes are in each changed state.
    struct Counts: Codable, Hashable, Sendable {
        public let added: Int
        public let removed: Int
        public let modified: Int
        public let affected: Int

        public init(added: Int, removed: Int, modified: Int, affected: Int) {
            self.added = added
            self.removed = removed
            self.modified = modified
            self.affected = affected
        }
    }

    /// A function delta's review facts: its changed nodes and edges, without its graphs.
    struct Function: Codable, Hashable, Sendable {
        public let id: StableID
        /// The qualified name, as `FunctionFlowDelta.displayName` gives it.
        public let name: String
        public let change: Change
        public let counts: Counts
        public let classifications: [FlowChangeClassification]
        /// The highest noise level of the changed nodes when every change is noise, or nil when some change is real
        /// (`FlowNoiseFilter.noiseLevel(of:)`).
        public let noise: FlowNoiseLevel?
        /// The nodes that are not retained, in ID order.
        public let nodes: [Node]
        /// The control edges that are not retained, in ID order.
        public let edges: [Edge]
        /// The def-use edges that are not retained, in ID order.
        public let dataEdges: [DataEdge]
        /// The retained nodes that `edges` and `dataEdges` leave or enter, as stubs, in ID order. With `nodes`, they
        /// hold every end of every kept edge.
        public let endpoints: [Endpoint]

        init(_ function: FunctionFlowDelta) {
            let endpoints = NodeEndpoints(function)
            id = function.id
            name = function.displayName
            change = Change(function.entityChange)
            counts = Counts(
                added: function.count(of: .added),
                removed: function.count(of: .removed),
                modified: function.count(of: .modified),
                affected: function.count(of: .affected)
            )
            classifications = function.classifications
            noise = FlowNoiseFilter.noiseLevel(of: function)
            nodes = function.nodes.filter { $0.state != .retained }.map(Node.init)
            edges = function.edges.compactMap { Edge($0, endpoints: endpoints) }
            dataEdges = (function.dataFlow?.edges ?? []).compactMap { DataEdge($0, endpoints: endpoints) }
            let kept = Set(nodes.map(\.id))
            let ends = Set((
                edges.flatMap { [$0.source, $0.target, $0.oldSource, $0.oldTarget] }
                    + dataEdges.flatMap { [$0.definition, $0.use, $0.oldDefinition, $0.oldUse] }
            ).compactMap(\.self))
            self.endpoints = function.nodes
                .filter { ends.contains($0.id) && !kept.contains($0.id) }
                .map(Endpoint.init)
                .sorted { $0.id.rawValue < $1.id.rawValue }
        }
    }

    /// A retained node that a kept edge leaves or enters: enough to name and place it.
    struct Endpoint: Codable, Hashable, Sendable {
        public let id: StableID
        public let kind: FlowNodeKind
        /// The target label, or the base label for a node only the base has.
        public let label: String
        /// The base node's source ranges, or nil for a node the base does not have.
        public let oldRanges: [SourceRange]?
        /// The target node's source ranges, or nil for a node the target does not have.
        public let newRanges: [SourceRange]?

        init(_ node: FlowNodeDelta) {
            let shown = node.new ?? node.old
            id = node.id
            kind = shown?.kind ?? .basicBlock
            label = shown?.label ?? ""
            oldRanges = node.old?.sourceRanges
            newRanges = node.new?.sourceRanges
        }
    }

    /// A changed node: its kind, label and ranges on each side, and why it changed.
    struct Node: Codable, Hashable, Sendable {
        public let id: StableID
        public let kind: FlowNodeKind
        /// The target label, or the base label for a removed node.
        public let label: String
        /// The base label when it differs from `label`.
        public let oldLabel: String?
        public let state: DeltaState
        /// The base node's source ranges, or nil for a node the base does not have.
        public let oldRanges: [SourceRange]?
        /// The target node's source ranges, or nil for a node the target does not have.
        public let newRanges: [SourceRange]?
        public let noise: FlowNoiseLevel?
        public let causality: [CausalityLink]

        init(_ node: FlowNodeDelta) {
            let shown = node.new ?? node.old
            let shownLabel = shown?.label ?? ""
            id = node.id
            kind = shown?.kind ?? .basicBlock
            label = shownLabel
            oldLabel = node.old.map(\.label).flatMap { $0 == shownLabel ? nil : $0 }
            state = node.state
            oldRanges = node.old?.sourceRanges
            newRanges = node.new?.sourceRanges
            noise = node.noise
            causality = node.causality
        }
    }

    /// A changed control edge between two node deltas: the target edge, or the base edge for a removed one. An edge
    /// both graphs have, a modified one, also keeps the base edge's ends and label, which can differ; its kind
    /// does not.
    struct Edge: Codable, Hashable, Sendable {
        public let id: StableID
        public let state: DeltaState
        public let kind: FlowEdgeKind
        public let label: String?
        /// The node delta the edge leaves.
        public let source: StableID
        /// The node delta the edge enters.
        public let target: StableID
        /// The node delta the base edge leaves, for an edge both graphs have; otherwise nil.
        public let oldSource: StableID?
        /// The node delta the base edge enters, for an edge both graphs have; otherwise nil.
        public let oldTarget: StableID?
        /// The base edge's label, for an edge both graphs have whose base edge has a label; otherwise nil.
        public let oldLabel: String?

        init?(_ delta: FlowEdgeDelta, endpoints: NodeEndpoints) {
            guard delta.state != .retained, let edge = delta.new ?? delta.old else { return nil }
            let isNew = delta.new != nil
            let base = isNew ? delta.old : nil
            id = delta.id
            state = delta.state
            kind = edge.kind
            label = edge.label
            source = endpoints.delta(of: edge.source, isNew: isNew)
            target = endpoints.delta(of: edge.target, isNew: isNew)
            oldSource = base.map { endpoints.delta(of: $0.source, isNew: false) }
            oldTarget = base.map { endpoints.delta(of: $0.target, isNew: false) }
            oldLabel = base?.label
        }
    }

    /// A changed def-use edge between two node deltas: the target edge, or the base edge for a removed one. An edge
    /// both graphs have, a modified one, also keeps the base edge's ends and symbol, which can differ.
    struct DataEdge: Codable, Hashable, Sendable {
        public let id: StableID
        public let state: DeltaState
        public let symbol: String
        /// The node delta that defines `symbol`.
        public let definition: StableID
        /// The node delta that reads it.
        public let use: StableID
        /// The base edge's symbol, for an edge both graphs have; otherwise nil.
        public let oldSymbol: String?
        /// The node delta that defines `oldSymbol`, for an edge both graphs have; otherwise nil.
        public let oldDefinition: StableID?
        /// The node delta that reads `oldSymbol`, for an edge both graphs have; otherwise nil.
        public let oldUse: StableID?

        init?(_ delta: DataFlowEdgeDelta, endpoints: NodeEndpoints) {
            guard delta.state != .retained, let edge = delta.new ?? delta.old else { return nil }
            let isNew = delta.new != nil
            let base = isNew ? delta.old : nil
            id = delta.id
            state = delta.state
            symbol = edge.symbol
            definition = endpoints.delta(of: edge.definition, isNew: isNew)
            use = endpoints.delta(of: edge.use, isNew: isNew)
            oldSymbol = base?.symbol
            oldDefinition = base.map { endpoints.delta(of: $0.definition, isNew: false) }
            oldUse = base.map { endpoints.delta(of: $0.use, isNew: false) }
        }
    }
}

/// The node delta each graph node belongs to, so a summary's edges name node deltas on either side.
struct NodeEndpoints {
    private let old: [StableID: StableID]
    private let new: [StableID: StableID]

    init(_ function: FunctionFlowDelta) {
        var old: [StableID: StableID] = [:]
        var new: [StableID: StableID] = [:]
        for node in function.nodes {
            if let id = node.old?.id, old[id] == nil {
                old[id] = node.id
            }
            if let id = node.new?.id, new[id] == nil {
                new[id] = node.id
            }
        }
        self.old = old
        self.new = new
    }

    /// The node delta of graph node `id` on the target side when `isNew`, or else the base side; `id` itself when no
    /// node delta has it.
    func delta(of id: StableID, isNew: Bool) -> StableID {
        (isNew ? new[id] : old[id]) ?? id
    }
}
