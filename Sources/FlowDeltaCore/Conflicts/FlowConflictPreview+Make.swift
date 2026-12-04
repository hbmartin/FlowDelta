public extension FlowConflictPreview {
    /// Finds where the changes of two reports that share a base may interact.
    ///
    /// Each report compares the base with one branch. Functions correspond when their base entity IDs are equal,
    /// and their base node IDs come from the same base graph, so the two branches' changes compare on base
    /// coordinates. Added code stands at the nearest kept node before it in the branch's graph, or in source order
    /// when no kept node runs into it, and touches the base lines around where it stands in the text.
    ///
    /// Changes whose noise level is set (formatting, optional syntax or a rewrite) count only for textual overlap.
    /// Pass reports as analyzed, or after `FlowNoiseFilter.apply`; the preview reads `noise` either way.
    ///
    /// Findings that pair the same two changes collapse to the most severe kind. The findings are ranked (see
    /// `FlowConflictFinding.ranks(before:)`) and cut to `options.maxFindings`, counting the rest in `omittedCount`.
    /// The errors either report's analysis recorded are kept in `diagnostics`, labeled with the branch, and each file
    /// whose analysis failed on either branch adds a warning that the overlap there is unknown. Throws
    /// `baseMismatch` when the reports compare against different bases.
    static func make(
        left: RevisionFlowDeltaReport,
        right: RevisionFlowDeltaReport,
        options: FlowConflictOptions = .init()
    ) throws(FlowConflictPreviewError) -> FlowConflictPreview {
        guard left.base == right.base else {
            throw .baseMismatch(left: left.base, right: right.base)
        }
        var finder = ConflictFinder(
            left: ConflictSide(.left, report: left),
            right: ConflictSide(.right, report: right),
            options: options
        )
        finder.findAll()
        let ranked = finder.findings()
        // The options' setters do not clamp, so a mutated limit can be negative.
        let kept = Array(ranked.prefix(max(0, options.maxFindings)))
        let unknown = UnanalyzedFiles(left, right).notes(
            reports: ("the left branch", "the right branch", "both branches")
        ) {
            "Unknown overlap in \($0): it could not be analyzed on \($1), so the preview cannot tell where both "
                + "branches change it."
        }
        return FlowConflictPreview(
            base: left.base,
            left: left.target,
            right: right.target,
            findings: kept,
            omittedCount: ranked.count - kept.count,
            diagnostics: left.analysisErrors(labeled: "Left branch") + right.analysisErrors(labeled: "Right branch")
                + unknown
        )
    }
}

/// Where a finding is: its file and, inside a function, the function.
struct ConflictScope {
    let path: String
    let functionName: String?
    let functionID: StableID?

    init(path: String, functionName: String? = nil, functionID: StableID? = nil) {
        self.path = path
        self.functionName = functionName
        self.functionID = functionID
    }

    /// The scope of a function delta, on base coordinates.
    init(_ function: FunctionFlowDelta) {
        self.init(
            path: function.conflictBasePath,
            functionName: function.conflictQualifiedName,
            functionID: function.entityChange.old?.id
        )
    }
}

/// One change on one branch: a key that is unique on the branch, and where the change is.
struct ConflictEnd {
    let key: String
    let location: FlowConflictLocation

    init(key: String, location: FlowConflictLocation) {
        self.key = key
        self.location = location
    }

    init(_ unit: ConflictUnit) {
        self.init(key: unit.key, location: unit.location)
    }
}

/// The two changes a finding pairs.
struct ConflictPair {
    let left: ConflictEnd
    let right: ConflictEnd

    /// The pair of `first`, on `branch`, and `second`, on the other branch.
    init(_ branch: ConflictBranch, _ first: ConflictEnd, _ second: ConflictEnd) {
        left = branch == .left ? first : second
        right = branch == .left ? second : first
    }

    var key: String {
        left.key + "\u{0}" + right.key
    }
}

/// Collects the findings of a preview.
struct ConflictFinder {
    let left: ConflictSide
    let right: ConflictSide
    let options: FlowConflictOptions
    /// The best finding for each pair of changes, by pair key.
    private var best: [String: FlowConflictFinding] = [:]
    /// Base entity IDs of functions one branch removes, which a single finding covers.
    var coveredFunctions: Set<StableID> = []

    init(left: ConflictSide, right: ConflictSide, options: FlowConflictOptions) {
        self.left = left
        self.right = right
        self.options = options
    }

    func side(_ branch: ConflictBranch) -> ConflictSide {
        branch == .left ? left : right
    }

    mutating func findAll() {
        for baseID in left.functionsByBaseEntity.keys.sorted() {
            guard let leftFunction = left.functionsByBaseEntity[baseID],
                  let rightFunction = right.functionsByBaseEntity[baseID]
            else { continue }
            findInFunction(left: leftFunction, right: rightFunction)
        }
        for branch in [ConflictBranch.left, .right] {
            findCallInterference(changedBy: branch)
        }
        findBothAdd()
        findRenames()
        findTextualOverlap()
    }

    /// Keeps the finding unless a more severe or more confident one pairs the same changes.
    mutating func record(
        _ kind: FlowConflictKind,
        _ confidence: FlowConflictConfidence,
        scope: ConflictScope,
        pair: ConflictPair,
        baseNodeIDs: [StableID],
        symbol: String? = nil,
        prompt: String
    ) {
        let finding = FlowConflictFinding(
            id: StableID(
                namespace: "conflict-finding",
                components: [kind.rawValue, pair.left.key, pair.right.key, symbol ?? ""]
            ),
            kind: kind,
            confidence: confidence,
            path: scope.path,
            functionName: scope.functionName,
            functionID: scope.functionID,
            baseNodeIDs: baseNodeIDs,
            symbol: symbol,
            left: pair.left.location,
            right: pair.right.location,
            prompt: prompt
        )
        let key = pair.key
        if let current = best[key], !Self.outranks(finding, current) {
            return
        }
        best[key] = finding
    }

    /// The findings, one per pair of changes, in rank order.
    func findings() -> [FlowConflictFinding] {
        best.values.sorted { $0.ranks(before: $1) }
    }

    /// Whether `finding` describes a pair better than `current`: a more severe kind, then a higher confidence,
    /// then the smaller ID.
    private static func outranks(_ finding: FlowConflictFinding, _ current: FlowConflictFinding) -> Bool {
        (finding.kind.severity, finding.confidence.rank, finding.id)
            < (current.kind.severity, current.confidence.rank, current.id)
    }
}
