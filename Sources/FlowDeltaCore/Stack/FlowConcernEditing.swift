/// A change to how a revision's entity changes are grouped into concerns.
public enum FlowConcernEdit: Codable, Hashable, Sendable {
    /// Joins the concerns into one.
    case merge([StableID])
    /// Moves one changed entity, named by its `EntityChange.entityID`, into another concern.
    case move(member: StableID, to: StableID)
}

/// Why a concern edit cannot apply.
public enum FlowConcernEditError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No concern has the ID, before or after the earlier edits.
    case unknownConcern(StableID)
    /// No concern holds a changed entity with the ID.
    case unknownMember(StableID)

    public var description: String {
        switch self {
        case let .unknownConcern(id): "No concern has the ID \(id.rawValue)."
        case let .unknownMember(id): "No concern holds a changed entity with the ID \(id.rawValue)."
        }
    }
}

/// Merges concerns and moves changed entities between them, before a stack is planned.
///
/// Editing starts from the report's concerns as `FlowStackPlanner` reads them: changed entities that no concern
/// holds, which is every change in a report made before concerns, start in one behavioral concern per file.
///
/// An edited concern's ID derives from its sorted member IDs, so the same groups get the same IDs whatever order the
/// edits ran in. Its kind is the most significant of the kinds it combines (behavioral, then refactoring, then
/// cosmetic), and its title is regenerated: a behavioral concern names its first member in path and source order,
/// and the other kinds use their fixed titles. A concern's links follow their `from` member, so after a move a link
/// can name a member of another concern. Name references supply a preferred order, and member references order
/// slices according to the member change.
public struct FlowConcernEditing: Sendable {
    /// The report with the edited concerns.
    public private(set) var report: RevisionFlowDeltaReport
    private let index: StackEntityIndex
    /// Concern IDs that an edit replaced, mapped to the ID that replaced them.
    private var replacements: [StableID: StableID] = [:]

    public init(report: RevisionFlowDeltaReport) {
        let index = StackEntityIndex(report: report)
        self.index = index
        self.report = report.with(concerns: FlowConcern.stackConcerns(of: report, index: index))
    }

    /// The edited concerns, behavioral first.
    public var concerns: [FlowConcern] {
        report.concerns ?? []
    }

    /// The ID of the concern that now holds what `id` named, following the edits that replaced it, or nil when no
    /// concern does.
    public func currentID(of id: StableID) -> StableID? {
        let live = Set(concerns.map(\.id))
        var current = id
        var seen: Set<StableID> = []
        while !live.contains(current), let next = replacements[current], seen.insert(current).inserted {
            current = next
        }
        return live.contains(current) ? current : nil
    }

    public mutating func apply(_ edit: FlowConcernEdit) throws(FlowConcernEditError) {
        switch edit {
        case let .merge(ids): try merge(ids)
        case let .move(member, concern): try move(member: member, to: concern)
        }
    }

    /// Joins the concerns into one at the position of the first. Fewer than two distinct concerns is no change.
    public mutating func merge(_ ids: [StableID]) throws(FlowConcernEditError) {
        var selected: Set<StableID> = []
        for id in ids {
            guard let current = currentID(of: id) else { throw .unknownConcern(id) }
            selected.insert(current)
        }
        guard selected.count >= 2 else { return }
        var concerns = concerns
        let positions = concerns.indices.filter { selected.contains(concerns[$0].id) }
        let parts = positions.map { concerns[$0] }
        let merged = edited(
            kind: parts.map(\.kind).max { $0.stackRank < $1.stackRank } ?? .behavioral,
            members: parts.flatMap(\.memberIDs),
            links: parts.flatMap(\.links)
        )
        for position in positions.reversed() {
            concerns.remove(at: position)
        }
        concerns.insert(merged, at: positions[0])
        for part in parts {
            replace(part.id, with: merged.id)
        }
        report = report.with(concerns: FlowConcern.byKind(concerns))
    }

    /// Moves a changed entity into another concern. A concern left without members is removed.
    public mutating func move(member: StableID, to concern: StableID) throws(FlowConcernEditError) {
        guard let destinationID = currentID(of: concern) else { throw .unknownConcern(concern) }
        var concerns = concerns
        guard let sourceIndex = concerns.firstIndex(where: { $0.memberIDs.contains(member) }) else {
            throw .unknownMember(member)
        }
        guard let destinationIndex = concerns.firstIndex(where: { $0.id == destinationID }),
              destinationIndex != sourceIndex
        else { return }
        let source = concerns[sourceIndex]
        let destination = concerns[destinationIndex]
        let moved = source.links.filter { $0.from == member }
        concerns[destinationIndex] = edited(
            kind: [source.kind, destination.kind].max { $0.stackRank < $1.stackRank } ?? destination.kind,
            members: destination.memberIDs + [member],
            links: destination.links + moved
        )
        replace(destination.id, with: concerns[destinationIndex].id)
        let remaining = source.memberIDs.filter { $0 != member }
        if remaining.isEmpty {
            concerns.remove(at: sourceIndex)
        } else {
            concerns[sourceIndex] = edited(
                kind: source.kind,
                members: remaining,
                links: source.links.filter { $0.from != member }
            )
            replace(source.id, with: concerns[sourceIndex].id)
        }
        report = report.with(concerns: FlowConcern.byKind(concerns))
    }

    /// Records that `replacement` took the place of `id`. A replacement that is live again stops being replaced.
    private mutating func replace(_ id: StableID, with replacement: StableID) {
        replacements[replacement] = nil
        if id != replacement {
            replacements[id] = replacement
        }
    }

    /// A concern made by an edit: its ID derives from its sorted member IDs, its links are sorted, and its title is
    /// regenerated.
    private func edited(kind: FlowConcernKind, members: [StableID], links: [FlowConcernLink]) -> FlowConcern {
        let members = index.sorted(members)
        let links = Set(links).sorted { lhs, rhs in
            (lhs.from, lhs.to, lhs.reason.rawValue, lhs.isMemberReference.map { $0 ? 2 : 1 } ?? 0)
                < (rhs.from, rhs.to, rhs.reason.rawValue, rhs.isMemberReference.map { $0 ? 2 : 1 } ?? 0)
        }
        return FlowConcern(
            id: StableID(namespace: "edited-concern", components: members.map(\.rawValue).sorted()),
            kind: kind,
            title: FlowConcern.stackTitle(kind: kind, members: members, index: index),
            memberIDs: members,
            links: links
        )
    }
}
