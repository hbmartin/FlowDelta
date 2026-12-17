import Foundation

/// How a function's change in one iteration of a branch compares with its change in the next iteration, as
/// `git range-diff` marks commits.
public enum FlowInterdiffMarker: String, Codable, CaseIterable, Sendable {
    /// `=`: both iterations make the same change.
    case same
    /// `!`: both iterations change the function, differently.
    case differs
    /// `<`: only the previous iteration changes the function; the new iteration dropped the change.
    case dropped
    /// `>`: only the new iteration changes the function.
    case introduced

    /// The range-diff symbol: `=`, `!`, `<` or `>`.
    public var symbol: String {
        switch self {
        case .same: "="
        case .differs: "!"
        case .dropped: "<"
        case .introduced: ">"
        }
    }
}

/// How the two iterations of a function were compared.
public enum FlowInterdiffComparison: String, Codable, CaseIterable, Sendable {
    /// Flow graphs paired node by node.
    case flow
    /// Whole bodies compared by structural hash, because a limit or a missing flow graph stopped the node
    /// comparison.
    case body
}

/// Why both iterations' changes to a function are not the same.
public enum FlowInterdiffReason: String, Codable, CaseIterable, Sendable {
    /// Statements differ between the iterations' targets; the row's `nodes` list them.
    case statements
    /// Control flow between statements that did not change differs, as when statements were reordered.
    case controlFlow
    /// The whole bodies differ. Only a body comparison gives this reason.
    case body
    /// The declaration differs outside its body: its name, parameters, modifiers or kind.
    case declaration
    /// The function is in a different file in the two iterations' targets.
    case location
    /// The function's base side differs between the iterations, as after a rebase.
    case baseMoved
}

/// How a statement differs from the previous iteration's target to the new iteration's target.
public enum FlowInterdiffNodeChange: String, Codable, CaseIterable, Sendable {
    /// Only the new iteration's target has the statement.
    case added
    /// Only the previous iteration's target has the statement.
    case removed
    /// Both targets have the statement, with different code.
    case modified
}

/// The base and target of one iteration's comparison.
public struct FlowInterdiffRange: Codable, Hashable, Sendable {
    public let base: RevisionIdentity
    public let target: RevisionIdentity

    public init(base: RevisionIdentity, target: RevisionIdentity) {
        self.base = base
        self.target = target
    }
}

/// A function's change in one iteration.
public struct FlowInterdiffChange: Codable, Hashable, Sendable {
    public let kind: EntityChangeKind
    /// The path on the target side, or on the base side for a removal.
    public let path: String
    /// The qualified name on the target side, or on the base side for a removal.
    public let qualifiedName: String
    /// The ID of the change's function delta in its report, or nil when the report has none.
    public let functionID: StableID?

    public init(kind: EntityChangeKind, path: String, qualifiedName: String, functionID: StableID?) {
        self.kind = kind
        self.path = path
        self.qualifiedName = qualifiedName
        self.functionID = functionID
    }
}

/// A statement that differs between the previous and the new iteration's targets.
public struct FlowInterdiffNode: Codable, Hashable, Sendable, Identifiable {
    /// The node's ID in the comparison of the two targets.
    public let id: StableID
    public let change: FlowInterdiffNodeChange
    public let kind: FlowNodeKind
    /// The statement in the previous iteration's target, or nil when only the new one has it.
    public let previousLabel: String?
    /// The statement in the new iteration's target, or nil when only the previous one has it.
    public let currentLabel: String?
    /// The zero-based first line of the statement in the previous iteration's target.
    public let previousLine: Int?
    /// The zero-based first line of the statement in the new iteration's target.
    public let currentLine: Int?
    /// Whether the difference comes only from the base moving: neither iteration's author changed the statement
    /// and the bases differ there.
    public let rebased: Bool

    public init(
        id: StableID,
        change: FlowInterdiffNodeChange,
        kind: FlowNodeKind,
        previousLabel: String?,
        currentLabel: String?,
        previousLine: Int?,
        currentLine: Int?,
        rebased: Bool
    ) {
        self.id = id
        self.change = change
        self.kind = kind
        self.previousLabel = previousLabel
        self.currentLabel = currentLabel
        self.previousLine = previousLine
        self.currentLine = currentLine
        self.rebased = rebased
    }
}

/// One function that either iteration changes, and how the two changes compare.
public struct FlowInterdiffRow: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let marker: FlowInterdiffMarker
    /// The path in the new iteration, or in the previous one for a dropped change.
    public let path: String
    /// The qualified name in the new iteration, or in the previous one for a dropped change.
    public let qualifiedName: String
    /// The change in the previous iteration, or nil for an introduced change.
    public let previous: FlowInterdiffChange?
    /// The change in the new iteration, or nil for a dropped change.
    public let current: FlowInterdiffChange?
    /// How the iterations were compared, or nil when only one iteration changes the function.
    public let comparison: FlowInterdiffComparison?
    /// Why the changes are not the same, in declaration order. Empty for `=`, `<` and `>` rows.
    public let reasons: [FlowInterdiffReason]
    /// The differing statements, by line, at most the interdiff's per-row limit.
    public let nodes: [FlowInterdiffNode]
    /// The number of differing statements, including any that `nodes` leaves out.
    public let differingNodeCount: Int
    /// The number of differing statements whose difference comes only from the base moving, including any that
    /// `nodes` leaves out.
    public let rebasedNodeCount: Int

    public init(
        id: StableID,
        marker: FlowInterdiffMarker,
        path: String,
        qualifiedName: String,
        previous: FlowInterdiffChange?,
        current: FlowInterdiffChange?,
        comparison: FlowInterdiffComparison?,
        reasons: [FlowInterdiffReason] = [],
        nodes: [FlowInterdiffNode] = [],
        differingNodeCount: Int? = nil,
        rebasedNodeCount: Int? = nil
    ) {
        self.id = id
        self.marker = marker
        self.path = path
        self.qualifiedName = qualifiedName
        self.previous = previous
        self.current = current
        self.comparison = comparison
        self.reasons = FlowInterdiffReason.allCases.filter(Set(reasons).contains)
        self.nodes = nodes
        self.differingNodeCount = differingNodeCount ?? nodes.count
        self.rebasedNodeCount = rebasedNodeCount ?? nodes.count(where: \.rebased)
    }
}

/// How each function's flow change in one iteration of a branch compares with its change in the next iteration,
/// such as before and after a force-push. Only functions that either iteration changes have rows.
public struct FlowInterdiff: Codable, Hashable, Sendable {
    /// The schema version this build writes.
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    /// The previous iteration's comparison.
    public let previous: FlowInterdiffRange
    /// The new iteration's comparison.
    public let current: FlowInterdiffRange
    /// The rows, sorted by path, qualified name, marker and ID. Rows marked `=` are listed only when the interdiff
    /// was made to include them.
    public let rows: [FlowInterdiffRow]
    /// The number of functions both iterations change the same way, listed in `rows` or not.
    public let unchangedCount: Int
    /// Limits that were hit, comparisons that fell back to whole bodies, and the errors either iteration's analysis
    /// reported, each message starting with the iteration, sorted by path and message. Code an analysis failed on
    /// looks unchanged or removed, so rows there are missing or wrong, except in a file whose analysis failed as a
    /// whole: a warning that starts `Not compared:` names the file, and the functions there that only one iteration
    /// changes get no row. Only the analysis errors have severity `.error`.
    public let diagnostics: [AnalysisDiagnostic]

    public init(
        previous: FlowInterdiffRange,
        current: FlowInterdiffRange,
        rows: [FlowInterdiffRow],
        unchangedCount: Int,
        diagnostics: [AnalysisDiagnostic] = []
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.previous = previous
        self.current = current
        self.rows = rows.sorted(by: Self.rowOrder)
        self.unchangedCount = unchangedCount
        self.diagnostics = diagnostics.sorted {
            ($0.path ?? "", $0.message, $0.id) < ($1.path ?? "", $1.message, $1.id)
        }
    }

    /// Whether the two iterations have different bases, as after a rebase.
    public var isRebased: Bool {
        previous.base != current.base
    }

    /// The number of functions both iterations change the same way that `rows` leaves out.
    public var omittedUnchangedCount: Int {
        max(0, unchangedCount - rows.count { $0.marker == .same })
    }

    private static func rowOrder(_ lhs: FlowInterdiffRow, _ rhs: FlowInterdiffRow) -> Bool {
        if !ExactPath.isSame(lhs.path, as: rhs.path) {
            return ExactPath.precedes(lhs.path, rhs.path)
        }
        if lhs.qualifiedName != rhs.qualifiedName {
            return lhs.qualifiedName < rhs.qualifiedName
        }
        let markers = FlowInterdiffMarker.allCases
        let left = markers.firstIndex(of: lhs.marker) ?? 0
        let right = markers.firstIndex(of: rhs.marker) ?? 0
        return left == right ? lhs.id < rhs.id : left < right
    }
}

/// What an interdiff lists and the limits it keeps to.
public struct FlowInterdiffOptions: Hashable, Sendable {
    /// Whether rows marked `=` are listed. They are counted either way.
    public var includeUnchanged: Bool
    /// The most differing statements a row lists; the row still counts the rest.
    public var maximumNodesPerRow: Int
    /// A function whose body has more syntax nodes than this, in either iteration, is compared as a whole body
    /// instead of node by node. Nil uses the analysis limits' `maximumSyntaxNodesPerEntity`, so raising that limit
    /// raises this one too.
    public var maximumSyntaxNodesPerEntity: Int?

    public init(
        includeUnchanged: Bool = false,
        maximumNodesPerRow: Int = 50,
        maximumSyntaxNodesPerEntity: Int? = nil
    ) {
        self.includeUnchanged = includeUnchanged
        self.maximumNodesPerRow = maximumNodesPerRow
        self.maximumSyntaxNodesPerEntity = maximumSyntaxNodesPerEntity
    }
}
