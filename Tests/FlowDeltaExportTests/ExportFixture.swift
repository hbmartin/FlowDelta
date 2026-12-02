import FlowDeltaCore

/// Small reports whose entity changes, node states and noise each test spells out.
enum ExportFixture {
    static let range = SourceRange(
        start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0),
        end: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
    )

    static func entity(
        _ name: String,
        path: String = "A.swift",
        qualifiedName: String? = nil,
        declarationHeader: [String]? = nil
    ) -> SourceEntity {
        SourceEntity(
            id: StableID(rawValue: "entity.\(name)"),
            kind: .function,
            name: name,
            qualifiedName: qualifiedName ?? "\(name)()",
            path: path,
            range: range,
            body: SyntaxNode(id: StableID(rawValue: "body.\(name)"), kind: "statements", range: range, text: ""),
            declarationHeader: declarationHeader
        )
    }

    static func change(
        _ kind: EntityChangeKind,
        _ name: String,
        path: String = "A.swift",
        qualifiedName: String? = nil
    ) -> EntityChange {
        let entity = entity(name, path: path, qualifiedName: qualifiedName)
        return EntityChange(
            kind: kind,
            old: kind == .added ? nil : entity,
            new: kind == .removed ? nil : entity,
            confidence: nil
        )
    }

    /// A node delta whose state is `state`. An affected node names the node delta that triggered it.
    static func node(
        _ id: String,
        _ state: DeltaState,
        noise: FlowNoiseLevel? = nil,
        triggeredBy trigger: String? = nil
    ) -> FlowNodeDelta {
        let node = FlowNode(id: StableID(rawValue: "node.\(id)"), kind: .basicBlock, label: id, sourceOrder: 0)
        let causality = trigger.map {
            [CausalityLink(
                triggerID: StableID(rawValue: $0),
                affectedID: StableID(rawValue: id),
                basis: .control,
                explanation: ""
            )]
        } ?? []
        return FlowNodeDelta(
            id: StableID(rawValue: id),
            old: state == .added ? nil : node,
            new: state == .removed ? nil : node,
            state: state,
            causality: causality,
            noise: noise
        )
    }

    static func function(
        _ change: EntityChange,
        nodes: [FlowNodeDelta],
        edges: [FlowEdgeDelta] = []
    ) -> FunctionFlowDelta {
        FunctionFlowDelta(
            id: StableID(rawValue: "function.\(change.entityID?.rawValue ?? "")"),
            entityChange: change,
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: nodes,
            edges: edges
        )
    }

    static func report(
        _ changes: [EntityChange],
        functions: [FunctionFlowDelta] = [],
        concerns: [FlowConcern]? = nil
    ) -> RevisionFlowDeltaReport {
        let snapshot = SourceSnapshot(path: "A.swift", revision: RevisionIdentity("r"), language: .swift, text: "")
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [FileFlowDelta(
                comparison: FileComparison(old: snapshot, new: snapshot),
                entityChanges: changes,
                functionDeltas: functions
            )],
            concerns: concerns
        )
    }

    static func concern(_ kind: FlowConcernKind, _ names: String...) -> FlowConcern {
        FlowConcern(
            id: StableID(rawValue: "concern.\(kind.rawValue).\(names.joined(separator: "."))"),
            kind: kind,
            title: names.joined(separator: ", "),
            memberIDs: names.map { StableID(rawValue: "entity.\($0)") },
            links: []
        )
    }

    /// `text` without ANSI SGR escape sequences.
    static func strippingANSI(_ text: String) -> String {
        var result = ""
        var escaping = false
        for scalar in text.unicodeScalars {
            if scalar == "\u{1B}" {
                escaping = true
            } else if escaping {
                escaping = scalar != "m"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
