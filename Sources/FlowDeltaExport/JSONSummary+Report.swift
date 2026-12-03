import FlowDeltaCore

public extension FlowDeltaJSONSummary {
    /// The summary read back as a report, for the outputs a summary can make: the table, with or without concern
    /// groups and unchanged entities, and `FlowDeltaGate` under the `show-all` policy. Both match the full report
    /// the summary was written from when ``noisePolicy`` is `show-all`; under another policy they match that
    /// report with the policy's noise shown as unchanged.
    ///
    /// Nothing else that needs graphs, syntax or sources works from it. Files have empty sources and no diff,
    /// entities have empty bodies, and there is no call graph. Function deltas have only the changed nodes, with the
    /// node delta's ID on both sides and source order 0, and no flow or data-flow graphs or edit script. A function
    /// whose changes are all noise (``Function/noise``) has no edges either, because the gate cannot otherwise
    /// see that its edges only follow that noise; any other function keeps its changed control and def-use edges.
    var report: RevisionFlowDeltaReport {
        RevisionFlowDeltaReport(
            base: base,
            target: target,
            files: files.map { $0.fileDelta(base: base, target: target) },
            diagnostics: diagnostics,
            concerns: concerns
        )
    }
}

public extension FlowDeltaReportExporter {
    /// `report` as summary JSON (``FlowDeltaJSONSummary``), as the noise policy and walkthrough of `options` show
    /// it, recording that noise policy, with `appendices` by key as JSON output writes them: pretty-printed with
    /// sorted keys and a final newline.
    /// Throws ``FlowDeltaExportAppendixError`` for an empty or repeated appendix key.
    func jsonSummary(
        _ report: RevisionFlowDeltaReport,
        options: FlowDeltaExportOptions = .default,
        appendices: [any FlowDeltaExportAppendix] = []
    ) throws -> String {
        var values: [String: FlowDeltaJSONValue] = [:]
        for appendix in appendices {
            guard !appendix.key.isEmpty else { throw FlowDeltaExportAppendixError.emptyKey }
            guard values[appendix.key] == nil else {
                throw FlowDeltaExportAppendixError.duplicateKey(appendix.key)
            }
            values[appendix.key] = try appendix.json()
        }
        let context = ExportContext(report: report, options: options)
        return try encode(FlowDeltaJSONSummary(
            report: context.report,
            noisePolicy: options.noise,
            walkthrough: context.walkthrough,
            appendices: values
        ))
    }
}

private extension FlowDeltaJSONSummary.File {
    func fileDelta(base: RevisionIdentity, target: RevisionIdentity) -> FileFlowDelta {
        func snapshot(_ path: String?, _ revision: RevisionIdentity) -> SourceSnapshot? {
            path.map { SourceSnapshot(path: $0, revision: revision, language: language, text: "") }
        }
        return FileFlowDelta(
            comparison: FileComparison(old: snapshot(oldPath, base), new: snapshot(newPath, target)),
            entityChanges: entityChanges.map(\.entityChange),
            functionDeltas: functions.map(\.functionDelta),
            diagnostics: diagnostics
        )
    }
}

private extension FlowDeltaJSONSummary.Change {
    var entityChange: EntityChange {
        EntityChange(kind: kind, old: old?.sourceEntity, new: new?.sourceEntity, confidence: confidence)
    }
}

private extension FlowDeltaJSONSummary.Entity {
    /// The entity with an empty body over its range.
    var sourceEntity: SourceEntity {
        SourceEntity(
            id: id,
            kind: kind,
            name: name,
            qualifiedName: qualifiedName,
            path: path,
            range: range,
            body: SyntaxNode(
                id: StableID(namespace: "summary-body", components: [id.rawValue]),
                kind: "summary",
                range: range,
                text: ""
            ),
            parameterNames: parameterNames,
            resultNames: resultNames,
            declarationHeader: declarationHeader,
            containerPath: containerPath
        )
    }
}

private extension FlowDeltaJSONSummary.Function {
    var functionDelta: FunctionFlowDelta {
        let keepsEdges = noise == nil
        let dataEdges = keepsEdges ? dataEdges.map(\.edgeDelta) : []
        return FunctionFlowDelta(
            id: id,
            entityChange: change.entityChange,
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: nodes.map(\.nodeDelta),
            edges: keepsEdges ? edges.map(\.edgeDelta) : [],
            dataFlow: dataEdges.isEmpty ? nil : FunctionDataFlowDelta(oldGraph: nil, newGraph: nil, edges: dataEdges),
            classifications: classifications
        )
    }
}

private extension FlowDeltaJSONSummary.Node {
    var nodeDelta: FlowNodeDelta {
        func node(_ label: String, _ ranges: [SourceRange]?) -> FlowNode? {
            ranges.map { FlowNode(id: id, kind: kind, label: label, sourceRanges: $0, sourceOrder: 0) }
        }
        return FlowNodeDelta(
            id: id,
            old: node(oldLabel ?? label, oldRanges),
            new: node(label, newRanges),
            state: state,
            causality: causality,
            noise: noise
        )
    }
}

private extension FlowDeltaJSONSummary.Edge {
    /// The edge delta, with the base edge's own ends and label when the summary keeps them.
    var edgeDelta: FlowEdgeDelta {
        let edge = FlowEdge(id: id, source: source, target: target, kind: kind, label: label)
        let base = oldSource.flatMap { source in
            oldTarget.map { FlowEdge(id: id, source: source, target: $0, kind: kind, label: oldLabel) }
        }
        return FlowEdgeDelta(
            id: id,
            old: state == .added ? nil : base ?? edge,
            new: state == .removed ? nil : edge,
            state: state
        )
    }
}

private extension FlowDeltaJSONSummary.DataEdge {
    /// The edge delta, with the base edge's own ends and symbol when the summary keeps them.
    var edgeDelta: DataFlowEdgeDelta {
        let edge = DataFlowEdge(id: id, symbol: symbol, definition: definition, use: use)
        let base = oldDefinition.flatMap { definition in
            oldUse.map { DataFlowEdge(id: id, symbol: oldSymbol ?? symbol, definition: definition, use: $0) }
        }
        return DataFlowEdgeDelta(
            id: id,
            old: state == .added ? nil : base ?? edge,
            new: state == .removed ? nil : edge,
            state: state
        )
    }
}
