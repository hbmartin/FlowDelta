import FlowDeltaCore

extension EntityMatcher.Run {
    private struct ExactKey: Hashable {
        let kind: EntityKind
        let qualifiedName: String
    }

    /// A file is its path's bytes, so the same declaration in two files whose paths differ only in how an accent is
    /// composed has two keys.
    private struct SignatureKey: Hashable {
        let kind: EntityKind
        let path: ExactPath
        let container: String
        let name: String
    }

    private struct DigestKey: Hashable {
        let kind: EntityKind
        let digest: String
    }

    /// Bodies shorter than this match across containers only by name, because many unrelated stubs share them.
    static let minimumSharedBodyTokens = 12
    /// The weakest signature pair the tier accepts.
    static let signatureWeightFloor = 0.35
    /// The body Dice a lone signature candidate needs when it shares a parameter label.
    static let signatureBodyWithLabels = 0.2
    /// The body Dice a lone signature candidate needs when it shares no parameter label.
    static let signatureBodyAlone = 0.5

    // MARK: Exact names

    /// Pairs the same kind and qualified name. Duplicates, such as several extensions of one type or nested
    /// functions with one name, prefer the same file, then a similar body, then the same rank. The same file is the
    /// same path byte for byte, as `isSamePath(_:_:)` tells.
    func matchExactNames() {
        let groups = groups(
            oldKey: { ExactKey(kind: self.old.entities[$0].kind, qualifiedName: self.old.entities[$0].qualifiedName) },
            newKey: { ExactKey(kind: self.new.entities[$0].kind, qualifiedName: self.new.entities[$0].qualifiedName) }
        )
        for group in groups {
            if group.isOneToOne {
                record(old: group.old[0], new: group.new[0], tier: .exactName, score: 1)
                continue
            }
            let comparesBodies = max(group.old.count, group.new.count) <= Self.assignmentLimit
            let weights = group.old.enumerated().map { row, oldIndex in
                group.new.enumerated().map { column, newIndex -> Double? in
                    let samePath = isSamePath(oldIndex, newIndex)
                    let body = comparesBodies ? old.bag(oldIndex).dice(new.bag(newIndex)) : 0
                    return 0.6 * (samePath ? 1 : 0) + 0.25 * body
                        + 0.15 * group.rankSimilarity(row: row, column: column)
                }
            }
            for pair in Self.assign(weights) {
                record(old: group.old[pair.row], new: group.new[pair.column], tier: .exactName, score: 1)
            }
        }
    }

    /// Whether the old and the new entity are in one file, whose path has the same bytes on both sides: a path
    /// spelled with a precomposed accent names another file than one spelled with it decomposed.
    private func isSamePath(_ oldIndex: Int, _ newIndex: Int) -> Bool {
        ExactPath.isSame(old.entities[oldIndex].path, as: new.entities[newIndex].path)
    }

    // MARK: Signatures

    /// Pairs the same kind, file, container and name whose parameter clauses differ, weighing body tokens (0.5),
    /// parameter labels (0.3) and rank among the group's declarations (0.2).
    func matchSignatures() {
        let groups = groups(
            oldKey: { self.signatureKey(self.old, $0) },
            newKey: { self.signatureKey(self.new, $0) }
        )
        for group in groups {
            if group.isOneToOne {
                let oldIndex = group.old[0]
                let newIndex = group.new[0]
                let body = old.bag(oldIndex).dice(new.bag(newIndex))
                let labels = EntityMatcher.tokenDice(old.labels(oldIndex), new.labels(newIndex))
                let weight = 0.5 * body + 0.3 * labels + 0.2
                // Punctuation and keywords alone give unrelated bodies a Dice near 0.4, so a lone candidate needs
                // a shared label as well, or most of its body.
                guard labels > 0 && body >= Self.signatureBodyWithLabels || body >= Self.signatureBodyAlone,
                      weight >= Self.signatureWeightFloor
                else { continue }
                record(old: oldIndex, new: newIndex, tier: .signature, score: Self.signatureScore(weight))
                continue
            }
            let weights = group.old.enumerated().map { row, oldIndex in
                group.new.enumerated().map { column, newIndex -> Double? in
                    let body = old.bag(oldIndex).dice(new.bag(newIndex))
                    let labels = EntityMatcher.tokenDice(old.labels(oldIndex), new.labels(newIndex))
                    let weight = 0.5 * body + 0.3 * labels + 0.2 * group.rankSimilarity(row: row, column: column)
                    return weight >= Self.signatureWeightFloor ? weight : nil
                }
            }
            for pair in Self.assign(weights) {
                record(
                    old: group.old[pair.row],
                    new: group.new[pair.column],
                    tier: .signature,
                    score: Self.signatureScore(weights[pair.row][pair.column] ?? 0)
                )
            }
        }
    }

    private func signatureKey(_ side: EntityMatcher.Side, _ index: Int) -> SignatureKey {
        let entity = side.entities[index]
        return SignatureKey(
            kind: entity.kind,
            path: ExactPath(entity.path),
            container: side.containerKeys[index],
            name: entity.name
        )
    }

    /// A signature match is never as certain as an exact name or an identical body.
    private static func signatureScore(_ weight: Double) -> Double {
        min(max(weight, 0.5), 0.95)
    }

    // MARK: Structural hashes

    /// Pairs the same kind and body. Duplicate bodies prefer the same file, then the same container, then shared
    /// parameter labels.
    func matchStructuralHashes() {
        let groups = groups(
            oldKey: { DigestKey(kind: self.old.entities[$0].kind, digest: self.old.digest($0)) },
            newKey: { DigestKey(kind: self.new.entities[$0].kind, digest: self.new.digest($0)) }
        )
        for group in groups {
            let weights = group.old.map { oldIndex in
                group.new.map { newIndex -> Double? in
                    guard sharesEnoughToPair(oldIndex, newIndex) else { return nil }
                    let samePath = isSamePath(oldIndex, newIndex)
                    let sameContainer = old.containerKeys[oldIndex] == new.containerKeys[newIndex]
                    let labels = EntityMatcher.tokenDice(old.labels(oldIndex), new.labels(newIndex))
                    return 0.5 * (samePath ? 1 : 0) + 0.3 * (sameContainer ? 1 : 0) + 0.2 * labels
                }
            }
            for pair in Self.assign(weights) {
                record(old: group.old[pair.row], new: group.new[pair.column], tier: .structuralHash, score: 0.95)
            }
        }
    }

    /// Whether two bodies are long enough to identify a declaration, or the declarations share a container.
    private func sharesEnoughToPair(_ oldIndex: Int, _ newIndex: Int) -> Bool {
        old.containerKeys[oldIndex] == new.containerKeys[newIndex]
            || min(old.bag(oldIndex).count, new.bag(newIndex).count) >= Self.minimumSharedBodyTokens
    }

    // MARK: Fuzzy tokens

    /// Pairs the same kind whose body tokens reach the configured Dice threshold, solving each connected group of
    /// candidates as one assignment.
    func matchFuzzyTokens() {
        let threshold = configuration.fuzzyTokenThreshold
        var candidates: [FuzzyCandidate] = []
        let newIndices = new.unmatched
        for oldIndex in old.unmatched {
            let oldBag = old.bag(oldIndex)
            for newIndex in newIndices where old.entities[oldIndex].kind == new.entities[newIndex].kind {
                let newBag = new.bag(newIndex)
                guard oldBag.diceBound(newBag) >= threshold, sharesEnoughToPair(oldIndex, newIndex) else { continue }
                let score = oldBag.dice(newBag)
                if score >= threshold {
                    candidates.append(FuzzyCandidate(old: oldIndex, new: newIndex, score: score))
                }
            }
        }
        for component in Self.components(of: candidates) {
            let rows = Array(Set(component.map(\.old))).sorted()
            let columns = Array(Set(component.map(\.new))).sorted()
            var weights = Array(repeating: [Double?](repeating: nil, count: columns.count), count: rows.count)
            let rowOf = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1, $0) })
            let columnOf = Dictionary(uniqueKeysWithValues: columns.enumerated().map { ($1, $0) })
            for candidate in component {
                if let row = rowOf[candidate.old], let column = columnOf[candidate.new] {
                    weights[row][column] = candidate.score
                }
            }
            for pair in Self.assign(weights) {
                let score = weights[pair.row][pair.column] ?? threshold
                record(old: rows[pair.row], new: columns[pair.column], tier: .fuzzyTokens, score: score)
            }
        }
    }

    private struct FuzzyCandidate {
        let old: Int
        let new: Int
        let score: Double
    }

    /// Candidates split into connected groups, ordered by each group's first candidate.
    private static func components(of candidates: [FuzzyCandidate]) -> [[FuzzyCandidate]] {
        // Old entities are nodes 0…; new entities follow them, offset past the largest old index.
        let offset = (candidates.map(\.old).max() ?? -1) + 1
        var parent: [Int: Int] = [:]
        func root(_ node: Int) -> Int {
            var node = node
            while let next = parent[node], next != node {
                parent[node] = parent[next] ?? next
                node = next
            }
            return node
        }
        for candidate in candidates {
            let left = root(candidate.old)
            let right = root(offset + candidate.new)
            if left != right {
                parent[max(left, right)] = min(left, right)
            }
        }
        var slots: [Int: Int] = [:]
        var components: [[FuzzyCandidate]] = []
        for candidate in candidates {
            let key = root(candidate.old)
            if let slot = slots[key] {
                components[slot].append(candidate)
            } else {
                slots[key] = components.count
                components.append([candidate])
            }
        }
        return components
    }
}
