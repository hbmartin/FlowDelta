import FlowDeltaCore
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public struct EntityMatcherConfiguration: Sendable, Hashable {
    public var fuzzyTokenThreshold: Double

    public init(fuzzyTokenThreshold: Double = 0.80) {
        self.fuzzyTokenThreshold = fuzzyTokenThreshold
    }
}

public struct EntityTriage: Sendable, Hashable {
    public let matches: [EntityMatch]
    public let changes: [EntityChange]

    public init(matches: [EntityMatch], changes: [EntityChange]) {
        self.matches = matches
        self.changes = changes
    }
}

/// Pairs the entities of two revisions and classifies each pair, then lists the rest as added or removed.
///
/// The tiers run in order, and each sees only the entities the earlier tiers left unmatched:
/// 1. `exactName`: the same kind and qualified name.
/// 2. `signature`: the same kind, file, container and name with a different parameter clause, such as a method
///    whose parameter list grew. Because exact names go first, a new overload whose old sibling remains stays added.
/// 3. `structuralHash`: the same kind and body, when the body has at least 12 tokens or both share a container.
/// 4. `fuzzyTokens`: the same kind and body tokens whose Dice coefficient reaches the configured threshold, under the
///    same size-or-container rule.
///
/// A tier that finds several candidates for one entity solves an optimal assignment, and every order comes from the
/// entities' path, start and ID, so the result does not depend on the order of the input arrays.
public struct EntityMatcher: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Match")
    public let configuration: EntityMatcherConfiguration

    public init(configuration: EntityMatcherConfiguration = .init()) {
        self.configuration = configuration
    }

    public func triage(old oldEntities: [SourceEntity], new newEntities: [SourceEntity]) -> EntityTriage {
        let run = Run(old: oldEntities, new: newEntities, configuration: configuration)
        run.matchExactNames()
        run.matchSignatures()
        run.matchStructuralHashes()
        run.matchFuzzyTokens()

        let matches = run.matches.sorted(by: Self.matchOrder)
        let removed = run.old.unmatched.map { run.old.entities[$0] }
        let added = run.new.unmatched.map { run.new.entities[$0] }
        var changes = run.changes()
        changes += removed.map { EntityChange(kind: .removed, old: $0, new: nil, confidence: nil) }
        changes += added.map { EntityChange(kind: .added, old: nil, new: $0, confidence: nil) }
        changes.sort(by: Self.changeOrder)
        Self.logger.debug(
            "Triaged entities: \(matches.count) matched, \(removed.count) removed, \(added.count) added"
        )
        return EntityTriage(matches: matches, changes: changes)
    }

    /// Whether a matched pair is a rename, a move, an edit or neither. Only a different name or container is a
    /// rename; a different parameter clause in the same place is an edit of the declaration. Paths differ as git
    /// tells them apart, by their bytes, so a function that moves between two spellings of a folder's name, such as
    /// a precomposed and a decomposed accent, moves.
    static func changeKind(of match: EntityMatch, bodiesDiffer: Bool) -> EntityChangeKind {
        let old = match.old
        let new = match.new
        if old.name != new.name || containerKey(of: old) != containerKey(of: new) {
            return .renamed
        }
        if !ExactPath.isSame(old.path, as: new.path) {
            return .moved
        }
        // Adding `async`, a modifier or a conformance changes the declaration even when its body stays.
        if bodiesDiffer || old.qualifiedName != new.qualifiedName || !old.hasSameDeclarationHeader(as: new) {
            return .modified
        }
        return .unchanged
    }

    /// The container path as one string, which reads the same whether a dotted extension name was split or not.
    static func containerKey(of entity: SourceEntity) -> String {
        entity.resolvedContainerPath.joined(separator: ".")
    }

    /// The total order of one revision's entities: path, start, then ID. Two spellings of one path are two paths,
    /// in the order `ExactPath.precedes(_:_:)` gives them.
    static func entityOrder(_ lhs: SourceEntity, _ rhs: SourceEntity) -> Bool {
        if !ExactPath.isSame(lhs.path, as: rhs.path) {
            return ExactPath.precedes(lhs.path, rhs.path)
        }
        if lhs.range.start != rhs.range.start {
            return lhs.range.start < rhs.range.start
        }
        return lhs.id < rhs.id
    }

    private static func matchOrder(_ lhs: EntityMatch, _ rhs: EntityMatch) -> Bool {
        if let order = displayOrder(lhs.new, rhs.new) {
            return order
        }
        return lhs.old.id < rhs.old.id
    }

    private static func changeOrder(_ lhs: EntityChange, _ rhs: EntityChange) -> Bool {
        guard let left = lhs.new ?? lhs.old, let right = rhs.new ?? rhs.old else {
            return (lhs.new ?? lhs.old) == nil && (rhs.new ?? rhs.old) != nil
        }
        if let order = displayOrder(left, right) {
            return order
        }
        if lhs.kind != rhs.kind {
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
        return (lhs.old?.id.rawValue ?? "") < (rhs.old?.id.rawValue ?? "")
    }

    /// Path, start, qualified name, then ID; nil when the two are the same entity. Paths compare as in
    /// `entityOrder(_:_:)`.
    private static func displayOrder(_ lhs: SourceEntity, _ rhs: SourceEntity) -> Bool? {
        if !ExactPath.isSame(lhs.path, as: rhs.path) {
            return ExactPath.precedes(lhs.path, rhs.path)
        }
        if lhs.range.start != rhs.range.start {
            return lhs.range.start < rhs.range.start
        }
        if lhs.qualifiedName != rhs.qualifiedName {
            return lhs.qualifiedName < rhs.qualifiedName
        }
        return lhs.id == rhs.id ? nil : lhs.id < rhs.id
    }

    static func tokenDice(_ lhs: [String], _ rhs: [String]) -> Double {
        if lhs.isEmpty, rhs.isEmpty {
            return 1
        }
        var leftCounts = lhs.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        var intersection = 0
        for token in rhs where leftCounts[token, default: 0] > 0 {
            intersection += 1
            leftCounts[token, default: 0] -= 1
        }
        return (2 * Double(intersection)) / Double(lhs.count + rhs.count)
    }
}
