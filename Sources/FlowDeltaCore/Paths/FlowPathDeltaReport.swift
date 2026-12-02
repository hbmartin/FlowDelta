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

    /// Sorts `functions` by ID, then path and display name.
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
            (lhs.id, lhs.path, lhs.displayName) < (rhs.id, rhs.path, rhs.displayName)
        }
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
