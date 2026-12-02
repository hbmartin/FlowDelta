import FlowDeltaCore

extension FlowInterdiffAnalyzer {
    /// Candidates paired by index, and the indices left unpaired on each side, in index order.
    struct Pairing {
        var pairs: [(previous: Int, current: Int)] = []
        var dropped: [Int]
        var introduced: [Int]

        mutating func record(_ matched: [(previous: Int, current: Int)]) {
            guard !matched.isEmpty else { return }
            pairs += matched
            let pairedPrevious = Set(matched.map(\.previous))
            let pairedCurrent = Set(matched.map(\.current))
            dropped.removeAll(where: pairedPrevious.contains)
            introduced.removeAll(where: pairedCurrent.contains)
        }
    }

    /// A declaration's place: its kind, file and qualified name.
    private struct DeclarationKey: Hashable {
        let kind: EntityKind
        let path: String
        let qualifiedName: String

        init(_ entity: SourceEntity) {
            kind = entity.kind
            path = entity.path
            qualifiedName = entity.qualifiedName
        }
    }

    /// Pairs candidates that are one function: the same base entity by ID, then by declaration, then the same
    /// target declaration, then functions both iterations add that `EntityMatcher` matches over `callables`, every
    /// callable of each iteration's targets, under the same kind and qualified name.
    ///
    /// No other match pairs: a function with a different name or file pairs only through its base. Candidates with
    /// the same key pair in source order.
    func pair(
        _ previous: [FlowInterdiffSource],
        _ current: [FlowInterdiffSource],
        callables: (previous: [SourceEntity], current: [SourceEntity])
    ) -> Pairing {
        var pairing = Pairing(dropped: Array(previous.indices), introduced: Array(current.indices))
        pairing.record(Self.matchByKey(previous, current, pairing: pairing, side: \.old) { $0.id })
        pairing.record(Self.matchByKey(previous, current, pairing: pairing, side: \.old, key: DeclarationKey.init))
        pairing.record(Self.matchByKey(previous, current, pairing: pairing, side: \.new, key: DeclarationKey.init))
        pairing.record(matchAdditions(previous, current, pairing: pairing, callables: callables))
        pairing.pairs.sort { ($0.previous, $0.current) < ($1.previous, $1.current) }
        return pairing
    }

    /// The unpaired candidates whose `side` entities share a key, paired in source order within each key.
    private static func matchByKey(
        _ previous: [FlowInterdiffSource],
        _ current: [FlowInterdiffSource],
        pairing: Pairing,
        side: KeyPath<EntityChange, SourceEntity?>,
        key: (SourceEntity) -> some Hashable
    ) -> [(previous: Int, current: Int)] {
        let previousGroups = groups(pairing.dropped, of: previous, side: side, key: key)
        let currentGroups = groups(pairing.introduced, of: current, side: side, key: key)
        var matched: [(previous: Int, current: Int)] = []
        for (key, members) in previousGroups {
            guard let others = currentGroups[key] else { continue }
            matched += zip(members, others).map { (previous: $0, current: $1) }
        }
        return matched
    }

    /// The candidates at `indices` grouped by their `side` entity's key, each group in source order.
    private static func groups<Key: Hashable>(
        _ indices: [Int],
        of sources: [FlowInterdiffSource],
        side: KeyPath<EntityChange, SourceEntity?>,
        key: (SourceEntity) -> Key
    ) -> [Key: [Int]] {
        var groups: [Key: [(index: Int, entity: SourceEntity)]] = [:]
        for index in indices {
            guard let entity = sources[index].change[keyPath: side] else { continue }
            groups[key(entity), default: []].append((index, entity))
        }
        return groups.mapValues { members in
            members.sorted { ($0.entity.range.start, $0.entity.id) < ($1.entity.range.start, $1.entity.id) }
                .map(\.index)
        }
    }

    /// Functions both iterations add, without a base, that `EntityMatcher` matches over every callable of both
    /// iterations' targets under the same kind and qualified name, such as a new function whose file was renamed
    /// between iterations.
    private func matchAdditions(
        _ previous: [FlowInterdiffSource],
        _ current: [FlowInterdiffSource],
        pairing: Pairing,
        callables: (previous: [SourceEntity], current: [SourceEntity])
    ) -> [(previous: Int, current: Int)] {
        let previousAdded = Self.additions(pairing.dropped, of: previous)
        let currentAdded = Self.additions(pairing.introduced, of: current)
        guard !previousAdded.isEmpty, !currentAdded.isEmpty else { return [] }
        let triage = entityMatcher.triage(old: callables.previous, new: callables.current)
        return triage.matches.compactMap { match in
            guard match.old.kind == match.new.kind, match.old.qualifiedName == match.new.qualifiedName,
                  let old = previousAdded[match.old.id], let new = currentAdded[match.new.id]
            else { return nil }
            return (old, new)
        }
    }

    /// The candidates at `indices` that add a function, by their target's ID.
    private static func additions(_ indices: [Int], of sources: [FlowInterdiffSource]) -> [StableID: Int] {
        var additions: [StableID: Int] = [:]
        for index in indices where sources[index].change.old == nil {
            if let target = sources[index].change.new, additions[target.id] == nil {
                additions[target.id] = index
            }
        }
        return additions
    }
}
