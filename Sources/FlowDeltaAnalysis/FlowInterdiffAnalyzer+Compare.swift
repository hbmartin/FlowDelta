import FlowDeltaCore
import Foundation

extension FlowInterdiffAnalyzer {
    /// A pair's row and the diagnostics of any limit its comparison hit.
    struct PairComparison: Sendable {
        let row: FlowInterdiffRow
        let diagnostics: [AnalysisDiagnostic]
    }

    /// Compares a pair's targets and, when its bases differ and a differing statement could come from that, its
    /// bases.
    func compare(
        _ previous: FlowInterdiffSource,
        _ current: FlowInterdiffSource,
        limits: ComparisonLimits
    ) -> PairComparison {
        let targets = (previous.change.new.map(Fingerprint.init), current.change.new.map(Fingerprint.init))
        let bases = (previous.change.old.map(Fingerprint.init), current.change.old.map(Fingerprint.init))
        let name = targets.1?.entity.qualifiedName ?? targets.0?.entity.qualifiedName
            ?? bases.1?.entity.qualifiedName ?? bases.0?.entity.qualifiedName ?? "function"
        var diagnostics: [AnalysisDiagnostic] = []
        let heads = compareTargets(targets, previous: previous, current: current, limits: limits, name: name)
        diagnostics += heads.diagnostics
        let baseMoved = Fingerprint.differ(bases.0, bases.1)
        var base: FunctionFlowDelta?
        if baseMoved, case let .flow(iteration?) = heads.result,
           FlowInterdiffRow.hasRebaseCandidates(iteration, previous: previous, current: current)
        {
            let compared = compareBases(bases, previous: previous, current: current, limits: limits, name: name)
            base = compared.delta
            diagnostics += compared.diagnostics
        }
        let row = FlowInterdiffRow.paired(
            previous: previous,
            current: current,
            heads: heads.result,
            base: base,
            baseMoved: baseMoved,
            maximumNodes: limits.nodesPerRow
        )
        if row.differingNodeCount > row.nodes.count {
            diagnostics.append(AnalysisDiagnostic(
                severity: .information,
                code: .resourceLimit,
                message: "Listed \(row.nodes.count) of \(row.differingNodeCount) differing statements in \(name).",
                path: row.path
            ))
        }
        return PairComparison(row: row, diagnostics: diagnostics)
    }

    /// The targets compared node by node, or as whole bodies when a limit or a missing flow graph stops that.
    private func compareTargets(
        _ targets: (Fingerprint?, Fingerprint?),
        previous: FlowInterdiffSource,
        current: FlowInterdiffSource,
        limits: ComparisonLimits,
        name: String
    ) -> (result: FlowInterdiffHeads, diagnostics: [AnalysisDiagnostic]) {
        if targets.0 == nil, targets.1 == nil {
            return (.flow(nil), [])
        }
        if let old = targets.0, let new = targets.1, old.digest == new.digest {
            return (.flow(nil), [])
        }
        let entity = targets.1?.entity ?? targets.0?.entity
        if let count = Fingerprint.largest(targets, over: limits.syntaxNodes) {
            return (.body(differ: true), [diagnostic(
                "Compared whole bodies of \(name): \(count) syntax nodes exceed the limit of \(limits.syntaxNodes).",
                entity: entity
            )])
        }
        let graphs = (previous.function?.newGraph, current.function?.newGraph)
        guard targets.0 == nil || graphs.0 != nil, targets.1 == nil || graphs.1 != nil else {
            let expectsGraph = [targets.0, targets.1]
                .contains { $0.map { SourceAnalyzer.buildsFlow(for: $0.entity) } == true }
            let message = "Compared whole bodies of \(name): a report has no flow graph for it."
            return (.body(differ: true), expectsGraph ? [diagnostic(message, entity: entity)] : [])
        }
        let delta = build(
            old: targets.0?.entity,
            new: targets.1?.entity,
            graphs: graphs,
            dataGraphs: (previous.function?.dataFlow?.newGraph, current.function?.dataFlow?.newGraph)
        )
        return (.flow(delta), [])
    }

    /// The delta from the previous base to the new one, or nil with a diagnostic when a limit or a missing flow
    /// graph stops the comparison.
    private func compareBases(
        _ bases: (Fingerprint?, Fingerprint?),
        previous: FlowInterdiffSource,
        current: FlowInterdiffSource,
        limits: ComparisonLimits,
        name: String
    ) -> (delta: FunctionFlowDelta?, diagnostics: [AnalysisDiagnostic]) {
        let entity = bases.1?.entity ?? bases.0?.entity
        let prefix = "Did not tell the base's changes from the author's in \(name)"
        if let count = Fingerprint.largest(bases, over: limits.syntaxNodes) {
            return (nil, [diagnostic(
                "\(prefix): \(count) syntax nodes exceed the limit of \(limits.syntaxNodes).",
                entity: entity
            )])
        }
        let graphs = (previous.function?.oldGraph, current.function?.oldGraph)
        guard bases.0 == nil || graphs.0 != nil, bases.1 == nil || graphs.1 != nil else {
            return (nil, [diagnostic("\(prefix): a report has no flow graph for its base.", entity: entity)])
        }
        let delta = build(
            old: bases.0?.entity,
            new: bases.1?.entity,
            graphs: graphs,
            dataGraphs: (previous.function?.dataFlow?.oldGraph, current.function?.dataFlow?.oldGraph)
        )
        return (delta, [])
    }

    private func build(
        old: SourceEntity?,
        new: SourceEntity?,
        graphs: (ControlFlowGraph?, ControlFlowGraph?),
        dataGraphs: (DataFlowGraph?, DataFlowGraph?)
    ) -> FunctionFlowDelta {
        let kind: EntityChangeKind = old == nil ? .added : new == nil ? .removed : .modified
        let editScript = if let old, let new {
            syntaxMatcher.match(old: old.body, new: new.body)
        } else {
            nil as EditScript?
        }
        return deltaBuilder.build(
            entityChange: EntityChange(kind: kind, old: old, new: new, confidence: nil),
            editScript: editScript,
            oldGraph: graphs.0,
            newGraph: graphs.1,
            oldDataGraph: dataGraphs.0,
            newDataGraph: dataGraphs.1
        )
    }

    private func diagnostic(_ message: String, entity: SourceEntity?) -> AnalysisDiagnostic {
        AnalysisDiagnostic(
            severity: .warning,
            code: .resourceLimit,
            message: message,
            path: entity?.path,
            range: entity?.range
        )
    }
}

/// An entity's body digest and size, computed once.
private struct Fingerprint {
    let entity: SourceEntity
    let digest: String
    let nodeCount: Int

    init(_ entity: SourceEntity) {
        let index = SyntaxDigestIndex(entity.body)
        self.entity = entity
        digest = index.rootDigest
        nodeCount = index.count
    }

    /// Whether two sides differ: one is missing, or their bodies, declarations or files differ. Files differ by
    /// their paths' bytes.
    static func differ(_ lhs: Fingerprint?, _ rhs: Fingerprint?) -> Bool {
        guard let lhs, let rhs else { return (lhs == nil) != (rhs == nil) }
        return lhs.digest != rhs.digest || lhs.entity.kind != rhs.entity.kind
            || !ExactPath.isSame(lhs.entity.path, as: rhs.entity.path)
            || lhs.entity.qualifiedName != rhs.entity.qualifiedName
            || !lhs.entity.hasSameDeclarationHeader(as: rhs.entity)
    }

    /// The larger node count of the two sides, when it exceeds `limit`.
    static func largest(_ sides: (Fingerprint?, Fingerprint?), over limit: Int) -> Int? {
        let largest = [sides.0, sides.1].compactMap { $0?.nodeCount }.max()
        return largest.flatMap { $0 > limit ? $0 : nil }
    }
}
