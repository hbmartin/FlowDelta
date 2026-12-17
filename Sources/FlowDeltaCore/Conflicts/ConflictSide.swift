/// Which of the two branches a change is on.
enum ConflictBranch {
    case left
    case right

    var other: ConflictBranch {
        self == .left ? .right : .left
    }

    /// How a prompt names the branch, such as "the left branch".
    var phrase: String {
        self == .left ? "the left branch" : "the right branch"
    }

    var word: String {
        self == .left ? "left" : "right"
    }
}

/// One branch's report, indexed for the preview.
struct ConflictSide {
    let branch: ConflictBranch
    let report: RevisionFlowDeltaReport
    /// Every function delta in report order.
    let functions: [FunctionFlowDelta]
    /// Each function delta's change units, by function delta ID.
    let changes: [StableID: ConflictFunctionChanges]
    /// The function deltas whose entity the base has, by base entity ID.
    let functionsByBaseEntity: [StableID: FunctionFlowDelta]
    /// The callees each call-graph caller still calls, by caller node ID, sorted.
    let calleesByCaller: [StableID: [StableID]]
    let callGraphNodes: [StableID: CallGraphNode]
    let callNodeIdentities: CallNodeIdentity
    /// The base text of each file the report compares, by base path.
    /// Each file's base text, by the bytes of its base path.
    let baseTexts: [ExactPath: String]

    init(_ branch: ConflictBranch, report: RevisionFlowDeltaReport) {
        self.branch = branch
        self.report = report
        callNodeIdentities = CallNodeIdentity(report)
        functions = report.functionDeltas.sorted { $0.id < $1.id }
        var changes: [StableID: ConflictFunctionChanges] = [:]
        var functionsByBaseEntity: [StableID: FunctionFlowDelta] = [:]
        for function in functions {
            changes[function.id] = ConflictFunctionChanges(function)
            if let old = function.entityChange.old, functionsByBaseEntity[old.id] == nil {
                functionsByBaseEntity[old.id] = function
            }
        }
        self.changes = changes
        self.functionsByBaseEntity = functionsByBaseEntity
        var calleesByCaller: [StableID: [StableID]] = [:]
        for edge in report.callGraph?.edges ?? [] where edge.state != .removed {
            calleesByCaller[edge.caller, default: []].append(edge.callee)
        }
        self.calleesByCaller = calleesByCaller.mapValues { $0.sorted() }
        callGraphNodes = Dictionary(
            (report.callGraph?.nodes ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        baseTexts = Dictionary(
            report.files.compactMap { file in file.comparison.old.map { (ExactPath($0.path), $0.text) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func changes(of function: FunctionFlowDelta) -> ConflictFunctionChanges {
        changes[function.id] ?? ConflictFunctionChanges(function)
    }
}

extension FunctionFlowDelta {
    /// The function's short name, from the base when the base has it.
    var conflictShortName: String {
        entityChange.old?.name ?? entityChange.new?.name ?? displayName
    }

    /// The function's qualified name, from the base when the base has it.
    var conflictQualifiedName: String {
        entityChange.old?.qualifiedName ?? displayName
    }

    /// The function's path in the base, or on the branch for a function the base lacks.
    var conflictBasePath: String {
        entityChange.old?.path ?? path
    }

    /// Whether some statement changed in a way that is not noise.
    var changesBehavior: Bool {
        nodes.contains { node in
            guard node.state == .added || node.state == .removed || node.state == .modified, node.noise == nil else {
                return false
            }
            return (node.new ?? node.old)?.isStructural == false
        }
    }
}
