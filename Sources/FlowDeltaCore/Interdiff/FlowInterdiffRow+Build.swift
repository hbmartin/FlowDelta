import Foundation

/// A function's change in one iteration, and its function delta when the iteration's report has one.
package struct FlowInterdiffSource: Sendable {
    package let change: EntityChange
    package let function: FunctionFlowDelta?

    package init(change: EntityChange, function: FunctionFlowDelta?) {
        self.change = change
        self.function = function
    }

    /// The change as a row records it.
    var summary: FlowInterdiffChange {
        let entity = change.new ?? change.old
        return FlowInterdiffChange(
            kind: change.kind,
            path: entity?.path ?? "",
            qualifiedName: entity?.qualifiedName ?? "",
            functionID: function?.id
        )
    }
}

/// One of the two iterations an interdiff compares.
package enum FlowInterdiffIteration: Sendable {
    case previous
    case current
}

/// How the targets of the two iterations were compared.
package enum FlowInterdiffHeads: Sendable {
    /// Node by node. The delta runs from the previous target to the new one, and is nil when there was nothing to
    /// pair: neither iteration has a target, or both targets have the same body.
    case flow(FunctionFlowDelta?)
    /// As whole bodies, which differ or not.
    case body(differ: Bool)
}

package extension FlowInterdiffRow {
    /// The row of a change only one iteration makes: dropped from the previous iteration, or introduced in the
    /// current one.
    static func unpaired(_ source: FlowInterdiffSource, from iteration: FlowInterdiffIteration) -> FlowInterdiffRow {
        let summary = source.summary
        let isPrevious = iteration == .previous
        return FlowInterdiffRow(
            id: rowID(previous: isPrevious ? source : nil, current: isPrevious ? nil : source),
            marker: isPrevious ? .dropped : .introduced,
            path: summary.path,
            qualifiedName: summary.qualifiedName,
            previous: isPrevious ? summary : nil,
            current: isPrevious ? nil : summary,
            comparison: nil
        )
    }

    /// The row of a function both iterations change.
    ///
    /// Its differing statements are the iteration delta's added, removed and modified nodes that are not structural
    /// and not cosmetic noise, sorted by line. A rewrite is a difference: it is never hidden. A statement is
    /// `rebased` when, on each target that has it, the author left it as the base had it, at most changing its
    /// formatting or optional syntax, and `base` (the delta from the previous base to the new one) changes the base
    /// statement it came from. The row is `=` when it has no reason to differ.
    static func paired(
        previous: FlowInterdiffSource,
        current: FlowInterdiffSource,
        heads: FlowInterdiffHeads,
        base: FunctionFlowDelta?,
        baseMoved: Bool,
        maximumNodes: Int
    ) -> FlowInterdiffRow {
        var reasons: [FlowInterdiffReason] = []
        var nodes: [FlowInterdiffNode] = []
        let comparison: FlowInterdiffComparison
        switch heads {
        case let .flow(iteration):
            comparison = .flow
            if let iteration {
                let attribution = RebaseAttribution(previous: previous, current: current, base: base)
                nodes = differingNodes(of: iteration, attribution: attribution)
                if !nodes.isEmpty {
                    reasons.append(.statements)
                }
                if iteration.edges.contains(where: { edge in
                    edge.state != .retained
                        && (nodes.isEmpty || (edge.state == .modified && edge.new?.kind == .switchCase
                                && edge.old?.label == edge.new?.label))
                }) {
                    reasons.append(.controlFlow)
                }
            }
        case let .body(differ):
            comparison = .body
            if differ {
                reasons.append(.body)
            }
        }
        if declarationsDiffer(previous.change.new, current.change.new) {
            reasons.append(.declaration)
        }
        if let previousTarget = previous.change.new, let currentTarget = current.change.new,
           !ExactPath.isSame(previousTarget.path, as: currentTarget.path)
        {
            reasons.append(.location)
        }
        if baseMoved {
            reasons.append(.baseMoved)
        }
        let entity = current.change.new ?? current.change.old ?? previous.change.new ?? previous.change.old
        return FlowInterdiffRow(
            id: rowID(previous: previous, current: current),
            marker: reasons.isEmpty ? .same : .differs,
            path: entity?.path ?? "",
            qualifiedName: entity?.qualifiedName ?? "",
            previous: previous.summary,
            current: current.summary,
            comparison: comparison,
            reasons: reasons,
            nodes: Array(nodes.prefix(max(0, maximumNodes))),
            differingNodeCount: nodes.count,
            rebasedNodeCount: nodes.count(where: \.rebased)
        )
    }

    /// Whether any differing statement of `iteration` could come from the base moving: on each target that has it,
    /// its author left it as the base had it. Without one, comparing the bases cannot mark any statement `rebased`.
    static func hasRebaseCandidates(
        _ iteration: FunctionFlowDelta,
        previous: FlowInterdiffSource,
        current: FlowInterdiffSource
    ) -> Bool {
        let attribution = RebaseAttribution(previous: previous, current: current, base: nil)
        return iteration.nodes.contains { isDifference($0) && attribution.isUntouched($0) }
    }

    /// Whether a node of an iteration delta is a differing statement: added, removed or modified, not structural,
    /// and not cosmetic noise.
    private static func isDifference(_ node: FlowNodeDelta) -> Bool {
        guard node.state == .added || node.state == .removed || node.state == .modified,
              let flow = node.new ?? node.old, !flow.isStructural
        else { return false }
        return !isCosmetic(node.noise)
    }

    /// Whether noise is below a rewrite, so it does not change what a statement does.
    static func isCosmetic(_ noise: FlowNoiseLevel?) -> Bool {
        noise.map { $0 < .rewrite } ?? false
    }

    /// Whether two targets declare the function differently outside its body. A missing target is a statement
    /// difference, not a declaration difference.
    private static func declarationsDiffer(_ previous: SourceEntity?, _ current: SourceEntity?) -> Bool {
        guard let previous, let current else { return false }
        return previous.kind != current.kind || previous.qualifiedName != current.qualifiedName
            || !previous.hasSameDeclarationHeader(as: current)
    }

    private static func differingNodes(
        of iteration: FunctionFlowDelta,
        attribution: RebaseAttribution
    ) -> [FlowInterdiffNode] {
        let nodes = iteration.nodes.compactMap { node -> FlowInterdiffNode? in
            guard isDifference(node), let flow = node.new ?? node.old else { return nil }
            let change: FlowInterdiffNodeChange = switch node.state {
            case .added: .added
            case .removed: .removed
            default: .modified
            }
            return FlowInterdiffNode(
                id: node.id,
                change: change,
                kind: flow.kind,
                previousLabel: node.old?.label,
                currentLabel: node.new?.label,
                previousLine: node.old?.sourceRanges.first?.start.line,
                currentLine: node.new?.sourceRanges.first?.start.line,
                rebased: attribution.isRebased(node)
            )
        }
        let line = { (node: FlowInterdiffNode) in node.currentLine ?? node.previousLine ?? Int.max }
        return nodes.sorted { (line($0), $0.id) < (line($1), $1.id) }
    }

    private static func rowID(previous: FlowInterdiffSource?, current: FlowInterdiffSource?) -> StableID {
        StableID(
            namespace: "interdiff-row",
            components: [
                previous?.change.entityID?.rawValue ?? "",
                current?.change.entityID?.rawValue ?? ""
            ]
        )
    }
}

/// Decides which differences between two iterations' targets come only from the base moving.
private struct RebaseAttribution {
    /// Each author's node delta by its target node ID.
    private let previousByTarget: [StableID: FlowNodeDelta]
    private let currentByTarget: [StableID: FlowNodeDelta]
    /// The previous base's nodes that the base delta removes or modifies.
    private let changedInPreviousBase: Set<StableID>
    /// The new base's nodes that the base delta adds or modifies.
    private let changedInCurrentBase: Set<StableID>

    init(previous: FlowInterdiffSource, current: FlowInterdiffSource, base: FunctionFlowDelta?) {
        previousByTarget = Self.byTarget(previous.function)
        currentByTarget = Self.byTarget(current.function)
        let changed = (base?.nodes ?? []).filter { $0.state == .added || $0.state == .removed || $0.state == .modified }
        changedInPreviousBase = Set(changed.compactMap(\.old?.id))
        changedInCurrentBase = Set(changed.compactMap(\.new?.id))
    }

    private static func byTarget(_ function: FunctionFlowDelta?) -> [StableID: FlowNodeDelta] {
        var result: [StableID: FlowNodeDelta] = [:]
        for node in function?.nodes ?? [] {
            if let target = node.new?.id, result[target] == nil {
                result[target] = node
            }
        }
        return result
    }

    /// Whether every target side of `node` is a base statement its author left alone.
    func isUntouched(_ node: FlowNodeDelta) -> Bool {
        if let previousTarget = node.old, Self.untouchedBase(previousByTarget[previousTarget.id]) == nil {
            return false
        }
        if let currentTarget = node.new, Self.untouchedBase(currentByTarget[currentTarget.id]) == nil {
            return false
        }
        return true
    }

    /// Whether every target side of `node` is a base statement its author left alone, and the base delta changes
    /// at least one of those base statements.
    func isRebased(_ node: FlowNodeDelta) -> Bool {
        var movedWithBase = false
        if let previousTarget = node.old {
            guard let base = Self.untouchedBase(previousByTarget[previousTarget.id]) else { return false }
            movedWithBase = movedWithBase || changedInPreviousBase.contains(base)
        }
        if let currentTarget = node.new {
            guard let base = Self.untouchedBase(currentByTarget[currentTarget.id]) else { return false }
            movedWithBase = movedWithBase || changedInCurrentBase.contains(base)
        }
        return movedWithBase
    }

    /// The base node an author's node delta keeps, or nil when the author added it, rewrote it or really changed it.
    private static func untouchedBase(_ author: FlowNodeDelta?) -> StableID? {
        guard let author, let base = author.old else { return nil }
        switch author.state {
        case .retained, .affected: return base.id
        case .modified: return FlowInterdiffRow.isCosmetic(author.noise) ? base.id : nil
        case .added, .removed: return nil
        }
    }
}
