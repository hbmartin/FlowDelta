/// The changed execution paths of every function delta in a revision report. It is a document of its own, written
/// beside a `RevisionFlowDeltaReport` rather than inside it.
///
/// Make it from a report filtered with `FlowNoiseFilter.apply(_:to:)` for the review's noise policy, so the paths
/// left out are the ones the review hides. `FlowPathDelta` documents how paths are found, compared and limited.
public struct FlowPathDeltaReport: Codable, Hashable, Sendable {
    /// The version new documents write to `schemaVersion`.
    public static let currentSchemaVersion = 1
    /// What every rendering of paths says once: they are read from syntax, not run.
    public static let feasibilityNote =
        "Paths come from the code's syntax alone, so some may be infeasible at run time."

    public let schemaVersion: Int
    public let base: RevisionIdentity
    public let target: RevisionIdentity
    /// `feasibilityNote` when the document was written.
    public let note: String
    /// One path delta per function delta, sorted by function delta ID.
    public let functions: [FlowPathDelta]

    /// Sorts `functions` by ID, path, display name and entity ID.
    public init(
        base: RevisionIdentity,
        target: RevisionIdentity,
        functions: [FlowPathDelta],
        schemaVersion: Int = FlowPathDeltaReport.currentSchemaVersion,
        note: String = FlowPathDeltaReport.feasibilityNote
    ) {
        self.schemaVersion = schemaVersion
        self.base = base
        self.target = target
        self.note = note
        self.functions = functions.sorted { lhs, rhs in
            (lhs.id, lhs.path, lhs.displayName, lhs.entityID?.rawValue ?? "")
                < (rhs.id, rhs.path, rhs.displayName, rhs.entityID?.rawValue ?? "")
        }
    }

    /// The function's report entry. Older reports use path, name and node membership to distinguish overloads.
    package func delta(for function: FunctionFlowDelta, containing nodeID: StableID? = nil) -> FlowPathDelta? {
        let candidates = functions.filter { $0.id == function.id && $0.path == function.path }
        if candidates.count == 1, candidates[0].entityID == nil {
            return candidates[0]
        }
        if let entityID = function.entityChange.entityID,
           let exact = candidates.first(where: { $0.entityID == entityID })
        {
            return exact
        }
        let legacy = candidates.filter { $0.entityID == nil && $0.displayName == function.displayName }
        if let nodeID, let match = legacy.first(where: { delta in
            delta.paths.contains { $0.steps.contains { $0.nodeID == nodeID } }
        }) {
            return match
        }
        let nodeIDs = Set(function.nodes.map(\.id))
        return legacy.first { delta in
            delta.paths.contains { $0.steps.contains { nodeIDs.contains($0.nodeID) } }
        } ?? legacy.first { $0.paths.isEmpty }
    }

    /// The path delta of each function delta in `report`, which should already be noise-filtered.
    public init(report: RevisionFlowDeltaReport, options: FlowPathOptions = .init()) {
        self.init(
            base: report.base,
            target: report.target,
            functions: report.functionDeltas.map { FlowPathDelta(function: $0, options: options) }
        )
    }

    /// How many path changes of `kind` the functions list.
    public func count(of kind: FlowPathChangeKind) -> Int {
        functions.reduce(0) { $0 + $1.count(of: kind) }
    }
}
