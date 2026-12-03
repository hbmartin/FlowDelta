import FlowDeltaCore

/// Small reports for the stack tests. An entity's ID is its name, and it spans whole zero-based lines.
enum StackFixture {
    static func location(line: Int, column: Int = 0) -> SourceLocation {
        SourceLocation(
            utf8Offset: line * 100 + column,
            utf16Offset: line * 100 + column,
            line: line,
            utf16Column: column
        )
    }

    /// An entity of `kind` with the parameter clause `parameters` and the declaration header `header`, which is nil
    /// as in reports made before 0.3.2.
    static func entity(
        _ name: String,
        path: String,
        lines: ClosedRange<Int>,
        parameters: String = "()",
        header: [String]? = nil,
        kind: EntityKind = .function
    ) -> SourceEntity {
        let range = SourceRange(
            start: location(line: lines.lowerBound),
            end: location(line: lines.upperBound, column: 1)
        )
        return SourceEntity(
            id: StableID(rawValue: name),
            kind: kind,
            name: name,
            qualifiedName: "\(name)\(parameters)",
            path: path,
            range: range,
            body: SyntaxNode(id: StableID(rawValue: "body.\(name)"), kind: "block", range: range, text: name),
            declarationHeader: header
        )
    }

    /// A change of `kind` whose target side spans `lines` (or the base side, for a removal), and whose base side
    /// spans `oldLines`, or `lines` when that is nil.
    ///
    /// The target side declares `header` and `parameters`. The base side declares `oldHeader` and `oldParameters`,
    /// or the target side's when they are nil. Both sides are entities of `entityKind`.
    static func change(
        _ kind: EntityChangeKind,
        _ name: String,
        path: String,
        lines: ClosedRange<Int>,
        oldLines: ClosedRange<Int>? = nil,
        oldPath: String? = nil,
        header: [String]? = nil,
        oldHeader: [String]? = nil,
        parameters: String = "()",
        oldParameters: String? = nil,
        entityKind: EntityKind = .function
    ) -> EntityChange {
        let old = entity(
            name,
            path: oldPath ?? path,
            lines: oldLines ?? lines,
            parameters: oldParameters ?? parameters,
            header: oldHeader ?? header,
            kind: entityKind
        )
        let new = entity(name, path: path, lines: lines, parameters: parameters, header: header, kind: entityKind)
        switch kind {
        case .added: return EntityChange(kind: kind, old: nil, new: new, confidence: nil)
        case .removed: return EntityChange(kind: kind, old: old, new: nil, confidence: nil)
        default: return EntityChange(kind: kind, old: old, new: new, confidence: nil)
        }
    }

    struct File {
        var oldPath: String?
        var newPath: String?
        var changes: [EntityChange]
        var diff: String?

        init(_ path: String, _ changes: [EntityChange], diff: String? = nil) {
            oldPath = path
            newPath = path
            self.changes = changes
            self.diff = diff
        }

        init(oldPath: String?, newPath: String?, _ changes: [EntityChange], diff: String? = nil) {
            self.oldPath = oldPath
            self.newPath = newPath
            self.changes = changes
            self.diff = diff
        }
    }

    struct Call {
        let caller: EntityChange
        let callee: EntityChange
        var state: DeltaState = .added
        /// Nil, as in reports made before 0.4.
        var resolution: CallResolution?
    }

    static func report(
        _ files: [File],
        concerns: [FlowConcern]? = nil,
        calls: [Call] = []
    ) -> RevisionFlowDeltaReport {
        let deltas = files.map { file in
            let old = file.oldPath.map {
                SourceSnapshot(path: $0, revision: RevisionIdentity("base"), language: .swift, text: "old\n")
            }
            let new = file.newPath.map {
                SourceSnapshot(path: $0, revision: RevisionIdentity("target"), language: .swift, text: "new\nnew\n")
            }
            return FileFlowDelta(
                comparison: FileComparison(old: old, new: new, unifiedDiff: file.diff),
                entityChanges: file.changes,
                functionDeltas: []
            )
        }
        let changes = files.flatMap(\.changes)
        let callGraph = CallGraph(
            nodes: changes.map { change in
                CallGraphNode(
                    id: CallGraphNode.stableID(for: change),
                    name: change.entityID?.rawValue ?? "",
                    state: .modified
                )
            },
            edges: calls.map {
                CallGraphEdge(
                    caller: CallGraphNode.stableID(for: $0.caller),
                    callee: CallGraphNode.stableID(for: $0.callee),
                    state: $0.state,
                    resolution: $0.resolution
                )
            }
        )
        return RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: deltas,
            callGraph: callGraph,
            concerns: concerns
        )
    }

    static func concern(
        _ id: String,
        _ kind: FlowConcernKind,
        _ members: [EntityChange],
        links: [FlowConcernLink] = []
    ) -> FlowConcern {
        FlowConcern(
            id: StableID(rawValue: id),
            kind: kind,
            title: id,
            memberIDs: members.compactMap(\.entityID),
            links: links
        )
    }

    static func reference(_ from: EntityChange, _ to: EntityChange) -> FlowConcernLink {
        FlowConcernLink(
            from: from.entityID ?? StableID(rawValue: "?"),
            to: to.entityID ?? StableID(rawValue: "?"),
            reason: .reference
        )
    }

    static func ids(_ values: String...) -> [StableID] {
        values.map(StableID.init(rawValue:))
    }
}
