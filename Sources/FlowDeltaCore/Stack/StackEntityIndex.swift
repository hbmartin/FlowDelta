/// A place in a revision's sources: a path and a UTF-16 offset on the side an entity is read from. Its path is the
/// path's bytes, so places in two files whose paths differ only in how an accent is composed are two places, in the
/// order `ExactPath` gives their paths.
struct StackPosition: Comparable, Hashable, Sendable {
    let path: ExactPath
    let offset: Int

    init(path: String, offset: Int) {
        self.path = ExactPath(path)
        self.offset = offset
    }

    static func < (lhs: StackPosition, rhs: StackPosition) -> Bool {
        (lhs.path, lhs.offset) < (rhs.path, rhs.offset)
    }
}

/// The changed entities of a report, which are the only entities a stack plans.
struct StackEntityIndex: Sendable {
    struct Entry: Sendable {
        let id: StableID
        let change: EntityChange
        /// The target entity, or the base entity for a removal.
        let entity: SourceEntity

        var position: StackPosition {
            StackPosition(path: entity.path, offset: entity.range.start.utf16Offset)
        }

        var member: FlowStackMember {
            FlowStackMember(
                id: id,
                qualifiedName: entity.qualifiedName,
                path: entity.path,
                change: change.kind,
                line: entity.range.start.line
            )
        }
    }

    /// Entries by entity ID. Read it by key only; `order` gives the iteration order.
    let entries: [StableID: Entry]
    /// Every changed entity's ID, in path and source order, then qualified name and ID.
    let order: [StableID]
    let analyzedFiles: [FileFlowDelta]
    let failures: FailedAnalysisFiles
    private let rank: [StableID: Int]

    init(report: RevisionFlowDeltaReport) {
        let failures = FailedAnalysisFiles(files: report.files, diagnostics: report.diagnostics)
        self.failures = failures
        analyzedFiles = failures.analyzed(in: report.files)
        var entries: [StableID: Entry] = [:]
        for file in analyzedFiles {
            for change in file.entityChanges where change.kind != .unchanged {
                guard let id = change.entityID, let entity = change.new ?? change.old,
                      entries[id] == nil else { continue }
                entries[id] = Entry(id: id, change: change, entity: entity)
            }
        }
        let order = entries.values.sorted { lhs, rhs in
            (lhs.position, lhs.entity.qualifiedName, lhs.id) < (rhs.position, rhs.entity.qualifiedName, rhs.id)
        }.map(\.id)
        self.entries = entries
        self.order = order
        rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
    }

    /// The known IDs among `ids`, without repeats, in path and source order.
    func sorted(_ ids: some Sequence<StableID>) -> [StableID] {
        Set(ids).compactMap { id in rank[id].map { (id, $0) } }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

extension FlowConcern {
    /// The fixed title of a refactoring or cosmetic group, or a title naming the first member of a behavioral group.
    static func stackTitle(kind: FlowConcernKind, members: [StableID], index: StackEntityIndex) -> String {
        switch kind {
        case .refactoring:
            return "Renames, moves and rewrites"
        case .cosmetic:
            return "Formatting and cosmetic changes"
        case .behavioral:
            guard let first = members.first else { return "Empty concern" }
            let name = index.entries[first]?.entity.name ?? first.rawValue
            let others = members.count - 1
            guard others > 0 else { return "`\(name)`" }
            return "`\(name)` and \(others) related change\(others == 1 ? "" : "s")"
        }
    }

    /// The concerns that stack planning and concern edits work on.
    ///
    /// Members that are not changed entities are dropped, a member that two concerns list stays with the first, and
    /// a concern left without members is dropped. Changed entities that no concern holds, which is every change of a
    /// report made before concerns, form one behavioral concern per file. Behavioral concerns come first.
    static func stackConcerns(of report: RevisionFlowDeltaReport, index: StackEntityIndex) -> [FlowConcern] {
        var claimed: Set<StableID> = []
        var concerns: [FlowConcern] = []
        for concern in report.concerns ?? [] {
            let members = index.sorted(concern.memberIDs.filter { !claimed.contains($0) })
            guard !members.isEmpty else { continue }
            claimed.formUnion(members)
            concerns.append(FlowConcern(
                id: concern.id,
                kind: concern.kind,
                title: concern.title,
                memberIDs: members,
                links: concern.links.filter { index.entries[$0.from] != nil && index.entries[$0.to] != nil }
            ))
        }
        var unclaimed: [ExactPath: [StableID]] = [:]
        var paths: [ExactPath] = []
        for id in index.order where !claimed.contains(id) {
            guard let path = index.entries[id].map({ ExactPath($0.entity.path) }) else { continue }
            if unclaimed[path] == nil {
                paths.append(path)
            }
            unclaimed[path, default: []].append(id)
        }
        for path in paths {
            let members = unclaimed[path] ?? []
            concerns.append(FlowConcern(
                id: StableID(namespace: "file-concern", components: [path.path]),
                kind: .behavioral,
                title: "Changes in `\(path.path)`",
                memberIDs: members,
                links: []
            ))
        }
        return byKind(concerns)
    }

    /// The concerns, behavioral first, then refactoring, then cosmetic, keeping their order within a kind.
    static func byKind(_ concerns: [FlowConcern]) -> [FlowConcern] {
        concerns.enumerated().sorted { lhs, rhs in
            (-lhs.element.kind.stackRank, lhs.offset) < (-rhs.element.kind.stackRank, rhs.offset)
        }.map(\.element)
    }
}
