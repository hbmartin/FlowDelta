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

        /// Whether both sides still have an unpaired candidate with a base, which matching the bases could pair.
        func hasUnpairedBases(_ previous: [FlowInterdiffSource], _ current: [FlowInterdiffSource]) -> Bool {
            dropped.contains { previous[$0].change.old != nil } && introduced.contains { current[$0].change.old != nil }
        }
    }

    /// The callables of each iteration's base that `EntityMatcher` matches to follow a function the upstream change,
    /// from the previous base to the new one, renamed or moved.
    struct BaseCallables {
        let previous: [SourceEntity]
        let current: [SourceEntity]
    }

    /// A declaration's place: its kind, file and qualified name. A file is its path's bytes, so declarations in two
    /// files whose paths differ only in how an accent is composed have two places.
    private struct DeclarationKey: Hashable {
        let kind: EntityKind
        let path: ExactPath
        let qualifiedName: String

        init(_ entity: SourceEntity) {
            kind = entity.kind
            path = ExactPath(entity.path)
            qualifiedName = entity.qualifiedName
        }
    }

    /// Pairs candidates that are one function, in this order:
    ///
    /// 1. the same base entity, by ID and then by kind, path and qualified name;
    /// 2. bases that `EntityMatcher` matches across `bases`, the callables the upstream change touches, so a function
    ///    whose base was renamed, moved or given another signature upstream still pairs. `bases` is called only when
    ///    both sides have an unpaired candidate with a base, and returns nil when the iterations share a base;
    /// 3. the same target declaration: kind, path and qualified name;
    /// 4. functions both iterations add that `EntityMatcher`, over `callables`, every callable of each iteration's
    ///    targets, matches by exact name or by signature (the same kind, file, container and name).
    ///
    /// No other match pairs: two functions whose names or files differ pair only through their bases or as one
    /// declaration whose parameters changed in place. Candidates with the same key pair in source order.
    func pair(
        _ previous: [FlowInterdiffSource],
        _ current: [FlowInterdiffSource],
        callables: (previous: [SourceEntity], current: [SourceEntity]),
        bases: () async throws -> BaseCallables?
    ) async throws -> Pairing {
        var pairing = Pairing(dropped: Array(previous.indices), introduced: Array(current.indices))
        pairing.record(Self.matchByKey(previous, current, pairing: pairing, side: \.old) { $0.id })
        pairing.record(Self.matchByKey(previous, current, pairing: pairing, side: \.old, key: DeclarationKey.init))
        if pairing.hasUnpairedBases(previous, current), let bases = try await bases() {
            pairing.record(matchMovedBases(previous, current, pairing: pairing, bases: bases))
        }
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

    /// The unpaired candidates whose bases `EntityMatcher` matches across the upstream change.
    private func matchMovedBases(
        _ previous: [FlowInterdiffSource],
        _ current: [FlowInterdiffSource],
        pairing: Pairing,
        bases: BaseCallables
    ) -> [(previous: Int, current: Int)] {
        let previousByBase = Self.byEntity(pairing.dropped, of: previous, side: \.old)
        let currentByBase = Self.byEntity(pairing.introduced, of: current, side: \.old)
        guard !previousByBase.isEmpty, !currentByBase.isEmpty else { return [] }
        return entityMatcher.triage(old: bases.previous, new: bases.current).matches.compactMap { match in
            guard let old = previousByBase[match.old.id], let new = currentByBase[match.new.id] else { return nil }
            return (old, new)
        }
    }

    /// Functions both iterations add, without a base, that `EntityMatcher` matches over every callable of both
    /// iterations' targets by exact name, such as a new function whose file was renamed between iterations, or by
    /// signature, such as a new function that gained a parameter or whose parameters a formatter rewrapped. A
    /// structural or fuzzy match never pairs, because unrelated functions in other files can share a body.
    private func matchAdditions(
        _ previous: [FlowInterdiffSource],
        _ current: [FlowInterdiffSource],
        pairing: Pairing,
        callables: (previous: [SourceEntity], current: [SourceEntity])
    ) -> [(previous: Int, current: Int)] {
        let additions = { (indices: [Int], sources: [FlowInterdiffSource]) in
            Self.byEntity(indices.filter { sources[$0].change.old == nil }, of: sources, side: \.new)
        }
        let previousAdded = additions(pairing.dropped, previous)
        let currentAdded = additions(pairing.introduced, current)
        guard !previousAdded.isEmpty, !currentAdded.isEmpty else { return [] }
        let triage = entityMatcher.triage(old: callables.previous, new: callables.current)
        return triage.matches.compactMap { match in
            guard match.confidence.tier == .exactName || match.confidence.tier == .signature,
                  let old = previousAdded[match.old.id], let new = currentAdded[match.new.id]
            else { return nil }
            return (old, new)
        }
    }

    /// The candidates at `indices` by the ID of their `side` entity, the first in source order for a repeated ID.
    private static func byEntity(
        _ indices: [Int],
        of sources: [FlowInterdiffSource],
        side: KeyPath<EntityChange, SourceEntity?>
    ) -> [StableID: Int] {
        var result: [StableID: Int] = [:]
        for index in indices {
            if let entity = sources[index].change[keyPath: side], result[entity.id] == nil {
                result[entity.id] = index
            }
        }
        return result
    }
}
