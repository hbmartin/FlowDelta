/// What two branches both touch, in severity order: the first case asks for the closest look.
public enum FlowConflictKind: String, Codable, CaseIterable, Sendable {
    /// Both branches modify or remove the same base statement, or both add code at the same place.
    case sameStatement
    /// One branch changes a definition, and the other changes a statement that reads it in the base.
    case dataConfluence
    /// One branch changes a decision, and the other changes a statement whose execution depends on it in the base.
    case controlConfluence
    /// One branch changes, renames or removes a function, and the other adds or changes a call to it.
    case callInterference
    /// Both branches add a declaration with the same qualified name in the same file and container.
    case bothAdd
    /// The base lines the two branches change overlap or touch.
    case textualOverlap

    /// The kind's rank: 0 for the most severe.
    public var severity: Int {
        Self.allCases.firstIndex(of: self) ?? Self.allCases.count
    }

    /// The kind in a few words, such as "same statement".
    public var displayName: String {
        switch self {
        case .sameStatement: "same statement"
        case .dataConfluence: "data confluence"
        case .controlConfluence: "control confluence"
        case .callInterference: "call interference"
        case .bothAdd: "both add"
        case .textualOverlap: "textual overlap"
        }
    }
}

/// How directly the analysis connects the two changes.
public enum FlowConflictConfidence: String, Codable, CaseIterable, Sendable {
    /// A direct link in the base: the same statement, one def-use edge, a direct control dependence, a call the call
    /// graph resolves to the function.
    case high
    /// A longer or indirect link: several def-use edges, transitive control dependence, code one branch adds.
    case medium
    /// A link through names or nearby lines only.
    case low

    /// The confidence's rank: 0 for `high`.
    public var rank: Int {
        Self.allCases.firstIndex(of: self) ?? Self.allCases.count
    }
}

/// Where one branch changes the code a finding is about.
public struct FlowConflictLocation: Codable, Hashable, Sendable {
    /// The file's path on that branch, or in the base for code the branch removed.
    public let path: String
    /// The code's range on that branch, or in the base for code the branch removed. Nil when the code has no range.
    public let range: SourceRange?
    /// What the code reads on that branch, or in the base for code the branch removed: a statement's label, or a
    /// declaration's qualified name.
    public let label: String
    /// How the branch changed the code: added, removed or modified.
    public let state: DeltaState

    public init(path: String, range: SourceRange?, label: String, state: DeltaState) {
        self.path = path
        self.range = range
        self.label = label
        self.state = state
    }
}

/// A place where the two branches' changes may interact: a prompt for review, not a merge result.
public struct FlowConflictFinding: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let kind: FlowConflictKind
    public let confidence: FlowConflictConfidence
    /// The file in the base, or on a branch for code the base does not have. A call interference is in the
    /// calling function's file.
    public let path: String
    /// The qualified name of the function the finding is in, or of the declaration both branches add; nil outside
    /// any function.
    public let functionName: String?
    /// The function's base entity ID, or nil for a function the base does not have or a finding outside any function.
    public let functionID: StableID?
    /// The base flow nodes involved, sorted. Added code stands at the base node it follows.
    public let baseNodeIDs: [StableID]
    /// The symbol a data confluence carries, or the function a call interference calls.
    public let symbol: String?
    public let left: FlowConflictLocation
    public let right: FlowConflictLocation
    /// What to check, in plain words.
    public let prompt: String

    public init(
        id: StableID,
        kind: FlowConflictKind,
        confidence: FlowConflictConfidence,
        path: String,
        functionName: String? = nil,
        functionID: StableID? = nil,
        baseNodeIDs: [StableID] = [],
        symbol: String? = nil,
        left: FlowConflictLocation,
        right: FlowConflictLocation,
        prompt: String
    ) {
        self.id = id
        self.kind = kind
        self.confidence = confidence
        self.path = path
        self.functionName = functionName
        self.functionID = functionID
        self.baseNodeIDs = Array(Set(baseNodeIDs)).sorted()
        self.symbol = symbol
        self.left = left
        self.right = right
        self.prompt = prompt
    }

    /// Whether the finding comes before `other`: more severe kinds first, then higher confidence, then by path, with
    /// two spellings of one path in byte order, function name (none last, as text and Markdown list findings outside
    /// functions last in their file) and ID.
    public func ranks(before other: FlowConflictFinding) -> Bool {
        if kind.severity != other.kind.severity {
            return kind.severity < other.kind.severity
        }
        if confidence.rank != other.confidence.rank {
            return confidence.rank < other.confidence.rank
        }
        if !ExactPath.isSame(path, as: other.path) {
            return ExactPath.precedes(path, other.path)
        }
        if functionName != other.functionName {
            return (functionName == nil ? 1 : 0, functionName ?? "")
                < (other.functionName == nil ? 1 : 0, other.functionName ?? "")
        }
        return id < other.id
    }
}

/// Limits for a conflict preview.
public struct FlowConflictOptions: Codable, Hashable, Sendable {
    /// The most findings a preview lists, at least 0; the rest are counted in `omittedCount`.
    public var maxFindings: Int
    /// The most def-use edges a data confluence may follow from the changed definition to the changed use, at
    /// least 1.
    public var maxDataHops: Int

    private enum CodingKeys: String, CodingKey {
        case maxFindings
        case maxDataHops
    }

    /// Raises limits below their minimum to it.
    public init(maxFindings: Int = 50, maxDataHops: Int = 4) {
        self.maxFindings = max(0, maxFindings)
        self.maxDataHops = max(1, maxDataHops)
    }

    /// Decodes the limits as `init(maxFindings:maxDataHops:)` takes them: a missing limit takes its default, and
    /// one below its minimum is raised to it.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        try self.init(
            maxFindings: container.decodeIfPresent(Int.self, forKey: .maxFindings) ?? defaults.maxFindings,
            maxDataHops: container.decodeIfPresent(Int.self, forKey: .maxDataHops) ?? defaults.maxDataHops
        )
    }
}

/// Why two reports cannot be previewed together.
public enum FlowConflictPreviewError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The reports compare against different base revisions, so their base node IDs do not correspond.
    case baseMismatch(left: RevisionIdentity, right: RevisionIdentity)

    public var description: String {
        switch self {
        case let .baseMismatch(left, right):
            "The two reports have different bases (\(left.value) and \(right.value)). Analyze both branches "
                + "against their merge base."
        }
    }
}

/// The places where two branches' changes, each made against the same base, may interact. It is a document of its
/// own, written beside the two branches' reports.
///
/// Findings are review prompts: they point at code to read together, and never decide how a merge turns out.
public struct FlowConflictPreview: Codable, Hashable, Sendable {
    /// The JSON schema version this build writes.
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    /// The revision both branches were compared against.
    public let base: RevisionIdentity
    /// The left branch's revision.
    public let left: RevisionIdentity
    /// The right branch's revision.
    public let right: RevisionIdentity
    /// The findings in rank order: see `FlowConflictFinding.ranks(before:)`.
    public let findings: [FlowConflictFinding]
    /// How many findings the `maxFindings` limit left out.
    public let omittedCount: Int
    /// The errors either branch's analysis reported, such as a file it could not parse or a function whose flow it
    /// could not build, each message starting with the branch, sorted by path, message and ID; nil when both
    /// analyses succeeded. Code an analysis failed on looks unchanged or removed, so findings there are missing or
    /// wrong. Each file whose analysis failed as a whole also has a warning that starts `Unknown overlap in`.
    /// Added in 0.4.
    public let diagnostics: [AnalysisDiagnostic]?

    /// Sorts `findings` in rank order, with no diagnostics.
    public init(
        base: RevisionIdentity,
        left: RevisionIdentity,
        right: RevisionIdentity,
        findings: [FlowConflictFinding],
        omittedCount: Int = 0
    ) {
        self.init(base: base, left: left, right: right, findings: findings, omittedCount: omittedCount, diagnostics: [])
    }

    /// Sorts `findings` in rank order and `diagnostics` by path, message and ID, keeping nil for none. Added in 0.4.
    public init(
        base: RevisionIdentity,
        left: RevisionIdentity,
        right: RevisionIdentity,
        findings: [FlowConflictFinding],
        omittedCount: Int = 0,
        diagnostics: [AnalysisDiagnostic]
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.base = base
        self.left = left
        self.right = right
        self.findings = findings.sorted { $0.ranks(before: $1) }
        self.omittedCount = omittedCount
        self.diagnostics = diagnostics.isEmpty ? nil : diagnostics.sorted {
            ($0.path ?? "", $0.message, $0.id) < ($1.path ?? "", $1.message, $1.id)
        }
    }
}
