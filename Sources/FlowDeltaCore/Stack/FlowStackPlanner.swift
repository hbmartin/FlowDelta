/// Plans the order in which to land a revision's concerns as a stack of branches, bottom first.
///
/// Each concern is a slice. A report made before concerns, and changed entities that no concern holds, get one
/// behavioral slice per file (see `FlowConcernEditing`), and a changed file without changed entities, such as one
/// whose imports changed, gets a behavioral slice of its own. So does a file whose analysis failed, as an unanalyzed
/// slice, so that the stack still lands its change.
///
/// Slices are ordered by the call graph, member uses and name references:
/// - A **required** edge puts a callee's slice before the slice of a caller that calls it in the target when the
///   caller needs the callee's change: the callee is new or renamed, or it moved or its interface may have changed
///   (see `callerNeeds(_:resolution:)`). A call that the graph resolved only by the callee's name needs a new or
///   renamed callee. A change to the callee's body alone orders nothing. A required edge also puts the slice of a
///   caller that stops calling a removed function before the slice that removes it.
/// - A **required** edge puts the slice of an entity that adds or changes a member, such as a computed property in
///   an extension, before the slice of an entity whose new body starts using it, and puts the slice of an entity
///   that stops using a member before the slice that removes it (see `MemberReferences`). A change to a member's
///   value or body alone orders nothing. A file whose analysis failed takes no part, not even through its aliases.
/// - A **preferred** edge puts the slice of an entity that a concern's `reference` link names before the slice of
///   the entity that names it. Preferred edges are kept in a fixed order while they leave the order acyclic.
/// - Slices whose required edges form a cycle collapse into one slice, which records the dependencies that closed
///   the cycle.
///
/// Among the slices that are ready to land, cosmetic slices go first, then refactorings, then behavior, then the
/// slice whose first member comes first by path and offset, then the smaller ID.
public enum FlowStackPlanner {
    public static func plan(
        _ report: RevisionFlowDeltaReport,
        alignment: FlowStackAlignment = .files
    ) -> FlowStackPlan {
        let index = StackEntityIndex(report: report)
        let files = StackFile.files(of: report, index: index)
        let units = StackUnit.units(
            concerns: FlowConcern.stackConcerns(of: report, index: index),
            files: files,
            index: index
        )
        let dependencies = dependencies(in: report, index: index)
        let graph = StackGraph(units: units, dependencies: dependencies)
        let division = StackAlignment(files: files, graph: graph, index: index, alignment: alignment)
        let slices = graph.order.map { slice in
            let draft = graph.slices[slice]
            return FlowStackSlice(
                id: draft.id,
                kind: draft.kind,
                title: draft.title,
                concernIDs: draft.units.compactMap { units[$0].concernID },
                members: index.sorted(draft.units.flatMap { units[$0].members })
                    .compactMap { index.entries[$0]?.member },
                files: division.sliceFiles[slice],
                hunks: division.sliceHunks[slice],
                cycle: draft.cycle,
                isUnanalyzed: draft.units.contains { units[$0].isUnanalyzed } ? true : nil
            )
        }
        return FlowStackPlan(
            base: report.base,
            target: report.target,
            alignment: alignment,
            slices: slices,
            edges: graph.edges,
            sharedFiles: division.sharedFiles,
            sharedHunks: division.sharedHunks,
            diagnostics: division.diagnostics
        )
    }

    /// The call, member and reference dependencies between changed entities, sorted by prerequisite, dependent and
    /// reason.
    static func dependencies(in report: RevisionFlowDeltaReport, index: StackEntityIndex) -> [FlowStackDependency] {
        let identities = CallNodeIdentity(report)
        var found: Set<FlowStackDependency> = []
        for edge in report.callGraph?.edges ?? [] {
            guard let caller = identities.change(for: edge.caller)?.entityID,
                  let change = identities.change(for: edge.callee), let callee = change.entityID,
                  caller != callee, index.entries[caller] != nil, index.entries[callee] != nil
            else { continue }
            if edge.state != .removed {
                if callerNeeds(change, resolution: edge.resolution) {
                    found.insert(FlowStackDependency(prerequisite: callee, dependent: caller, reason: .call))
                }
            } else if change.kind == .removed {
                found.insert(FlowStackDependency(prerequisite: caller, dependent: callee, reason: .removedCall))
            }
        }
        // A file whose analysis failed may still parse as text, but what it declares, such as an alias, is unknown.
        let memberReferences = MemberReferences.references(in: index.analyzedFiles)
        for reference in memberReferences where !reference.isBodyOnly {
            guard index.entries[reference.prerequisite] != nil, index.entries[reference.dependent] != nil else {
                continue
            }
            found.insert(FlowStackDependency(
                prerequisite: reference.prerequisite,
                dependent: reference.dependent,
                reason: .member
            ))
        }
        let memberDefiners = Dictionary(grouping: memberReferences, by: \.user).mapValues { Set($0.map(\.definer)) }
        for link in (report.concerns ?? []).flatMap(\.links) where link.reason == .reference {
            guard link.from != link.to, index.entries[link.from] != nil, index.entries[link.to] != nil else { continue }
            if link.isMemberReference == true || memberDefiners[link.from]?.contains(link.to) == true {
                continue
            }
            found.insert(FlowStackDependency(prerequisite: link.to, dependent: link.from, reason: .reference))
        }
        return found.sorted(by: FlowStackDependency.precedes)
    }

    /// Whether a caller that calls `callee` in the target needs the callee's change to build.
    ///
    /// - A callee that is new or renamed is always needed: the caller calls a name that only the target declares.
    /// - A call resolved only by its name needs nothing else. The name may belong to another declaration, so the match
    ///   is too weak to order slices, even for a callee whose signature changed.
    /// - Any other call, including one from a report made before resolutions, also needs a callee that moved, or
    ///   whose interface may have changed (see `mayChangeInterface(from:to:)`). A change to the body alone is not
    ///   needed.
    static func callerNeeds(_ callee: EntityChange, resolution: CallResolution?) -> Bool {
        switch callee.kind {
        case .added, .renamed:
            return true
        case .moved:
            return resolution != .name
        case .modified, .removed, .unchanged:
            guard resolution != .name else { return false }
            guard let old = callee.old, let new = callee.new else { return true }
            return mayChangeInterface(from: old, to: new)
        }
    }

    /// Whether a callee's change may change what its callers see.
    ///
    /// - A Python, TypeScript or JavaScript callee always may. Its header misses an inferred result type, and `export`,
    /// which
    ///   sits in the enclosing `export_statement` rather than in the declaration.
    /// - A callee without a header on either side may: reports made before 0.3.2 have none.
    /// - A callee whose header has no tokens on either side may. That is a declaration with no body field, such as a
    ///   Swift protocol requirement or subscript, or a TypeScript interface method, whose whole text is its body.
    /// - Otherwise the callee changes its interface when its header or parameter clause differs.
    private static func mayChangeInterface(from old: SourceEntity, to new: SourceEntity) -> Bool {
        let infersInterface = [old.path, new.path].contains { path in
            switch SourceLanguage(path: path) {
            case .typescript?, .javascript?, .python?: true
            case .swift?, .go?, .rust?, nil: false
            }
        }
        guard !infersInterface, let oldHeader = old.declarationHeader, let newHeader = new.declarationHeader,
              !oldHeader.isEmpty, !newHeader.isEmpty
        else { return true }
        return oldHeader != newHeader || parameterClause(of: old) != parameterClause(of: new)
    }

    /// The parameter clause of an entity's qualified name, from its first `(`, or an empty string without one.
    private static func parameterClause(of entity: SourceEntity) -> Substring {
        entity.qualifiedName.firstIndex(of: "(").map { entity.qualifiedName[$0...] } ?? ""
    }
}

extension FlowStackDependency {
    static func precedes(_ lhs: FlowStackDependency, _ rhs: FlowStackDependency) -> Bool {
        (lhs.prerequisite, lhs.dependent, lhs.reason.rawValue) < (rhs.prerequisite, rhs.dependent, rhs.reason.rawValue)
    }
}

/// A changed file and the changed entities on either of its sides.
struct StackFile {
    let comparison: FileComparison
    /// The changed entities whose base side is in the file's base path or whose target side is in its target path,
    /// in path and source order. A path is its bytes, so a file holds none of the entities of a file whose path
    /// differs only in how an accent is composed.
    let entityIDs: [StableID]
    /// Whether the file's analysis failed, so its changes are unknown.
    let analysisFailed: Bool

    var path: String {
        comparison.path
    }

    static func files(of report: RevisionFlowDeltaReport, index: StackEntityIndex) -> [StackFile] {
        var byOldPath: [ExactPath: [StableID]] = [:]
        var byNewPath: [ExactPath: [StableID]] = [:]
        for id in index.order {
            guard let change = index.entries[id]?.change else { continue }
            if let path = change.old?.path {
                byOldPath[ExactPath(path), default: []].append(id)
            }
            if let path = change.new?.path {
                byNewPath[ExactPath(path), default: []].append(id)
            }
        }
        return report.files.compactMap { file in
            let comparison = file.comparison
            if index.failures.contains(file) {
                return StackFile(comparison: comparison, entityIDs: [], analysisFailed: true)
            }
            let oldPath = comparison.old.map { ExactPath($0.path) }
            let newPath = comparison.new.map { ExactPath($0.path) }
            let old = oldPath.map { byOldPath[$0] ?? [] } ?? []
            let new = newPath.map { byNewPath[$0] ?? [] } ?? []
            let entityIDs = index.sorted(old + new)
            let isChanged = oldPath != newPath || comparison.old?.text != comparison.new?.text
            guard isChanged || !entityIDs.isEmpty else { return nil }
            return StackFile(comparison: comparison, entityIDs: entityIDs, analysisFailed: false)
        }
    }
}

/// A concern, or a changed file without changed entities: what a slice is made of.
struct StackUnit {
    let id: StableID
    let kind: FlowConcernKind
    let title: String
    let concernID: StableID?
    /// Entity IDs in path and source order.
    let members: [StableID]
    let position: StackPosition
    /// The path of a file without changed entities.
    let filePath: String?
    /// Whether the unit is a file whose analysis failed.
    let isUnanalyzed: Bool

    /// The units in position order, then ID order.
    static func units(concerns: [FlowConcern], files: [StackFile], index: StackEntityIndex) -> [StackUnit] {
        let concernUnits = concerns.compactMap { concern -> StackUnit? in
            guard let first = concern.memberIDs.first, let entry = index.entries[first] else { return nil }
            return StackUnit(
                id: concern.id,
                kind: concern.kind,
                title: concern.title,
                concernID: concern.id,
                members: concern.memberIDs,
                position: entry.position,
                filePath: nil,
                isUnanalyzed: false
            )
        }
        let fileUnits = files.filter(\.entityIDs.isEmpty).map { file in
            StackUnit(
                id: StableID(namespace: "stack-file", components: [file.path]),
                kind: .behavioral,
                title: file.analysisFailed
                    ? "Unanalyzed changes in `\(file.path)`"
                    : "Changes outside declarations in `\(file.path)`",
                concernID: nil,
                members: [],
                position: StackPosition(path: file.path, offset: 0),
                filePath: file.path,
                isUnanalyzed: file.analysisFailed
            )
        }
        return (concernUnits + fileUnits).sorted { ($0.position, $0.id) < ($1.position, $1.id) }
    }
}
