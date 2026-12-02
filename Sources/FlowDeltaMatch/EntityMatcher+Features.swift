import FlowDeltaCore

extension EntityMatcher {
    /// One revision's entities in their total order, with what the tiers compare, each computed at most once.
    final class Side {
        let entities: [SourceEntity]
        let containerKeys: [String]
        private(set) var isMatched: [Bool]
        private var bags: [TokenBag?]
        private var digests: [String?]
        private var labelLists: [[String]?]

        init(_ entities: [SourceEntity]) {
            let sorted = entities.sorted(by: EntityMatcher.entityOrder)
            self.entities = sorted
            containerKeys = sorted.map(EntityMatcher.containerKey(of:))
            isMatched = Array(repeating: false, count: sorted.count)
            bags = Array(repeating: nil, count: sorted.count)
            digests = Array(repeating: nil, count: sorted.count)
            labelLists = Array(repeating: nil, count: sorted.count)
        }

        /// The indices no tier has matched yet, in order.
        var unmatched: [Int] {
            entities.indices.filter { !isMatched[$0] }
        }

        func markMatched(_ index: Int) {
            isMatched[index] = true
        }

        /// The body's normalized tokens as a multiset.
        func bag(_ index: Int) -> TokenBag {
            if let bag = bags[index] {
                return bag
            }
            let bag = TokenBag(entities[index].body.normalizedTokens)
            bags[index] = bag
            return bag
        }

        func digest(_ index: Int) -> String {
            if let digest = digests[index] {
                return digest
            }
            let digest = entities[index].body.structuralDigest
            digests[index] = digest
            return digest
        }

        /// Swift argument labels, or parameter names in the other languages.
        func labels(_ index: Int) -> [String] {
            if let labels = labelLists[index] {
                return labels
            }
            let labels = ParameterLabels.labels(of: entities[index], containerKey: containerKeys[index])
            labelLists[index] = labels
            return labels
        }
    }

    /// A multiset of tokens for Dice coefficients.
    struct TokenBag {
        let counts: [String: Int]
        let count: Int

        init(_ tokens: [String]) {
            counts = tokens.reduce(into: [:]) { $0[$1, default: 0] += 1 }
            count = tokens.count
        }

        /// Twice the shared tokens over all tokens; 1 when both are empty.
        func dice(_ other: TokenBag) -> Double {
            if counts.isEmpty, other.counts.isEmpty {
                return 1
            }
            let (smaller, larger) = counts.count <= other.counts.count ? (counts, other.counts) : (other.counts, counts)
            // The sum does not depend on the order the dictionary yields its tokens.
            let shared = smaller.reduce(0) { $0 + min($1.value, larger[$1.key, default: 0]) }
            return 2 * Double(shared) / Double(count + other.count)
        }

        /// The largest Dice coefficient two bags of these sizes can reach.
        func diceBound(_ other: TokenBag) -> Double {
            if counts.isEmpty, other.counts.isEmpty {
                return 1
            }
            return 2 * Double(min(count, other.count)) / Double(count + other.count)
        }
    }

    /// Reads parameter labels from the parameter clause in a qualified name.
    enum ParameterLabels {
        /// The first word of each parameter: the argument label in Swift (`_` when unlabeled) and the parameter
        /// name elsewhere. Generic parameter clauses are skipped.
        static func labels(of entity: SourceEntity, containerKey: String) -> [String] {
            segments(of: clause(of: entity, containerKey: containerKey)).compactMap(label(of:))
        }

        /// The qualified name after the container and base name, such as `(of node: SyntaxNode)`.
        static func clause(of entity: SourceEntity, containerKey: String) -> Substring {
            let qualifiedName = entity.qualifiedName
            let prefix = containerKey.isEmpty ? entity.name : containerKey + "." + entity.name
            if qualifiedName.hasPrefix(prefix) {
                let rest = qualifiedName.dropFirst(prefix.count)
                if rest.isEmpty || rest.first == "(" {
                    return rest
                }
            }
            return qualifiedName.firstIndex(of: "(").map { qualifiedName[$0...] } ?? ""
        }

        /// The clause's parameters, split at commas outside brackets.
        static func segments(of clause: Substring) -> [Substring] {
            var inner = clause
            if inner.first == "(", inner.last == ")" {
                inner = inner.dropFirst().dropLast()
            }
            var result: [Substring] = []
            var depth = 0
            var start = inner.startIndex
            var previous: Character?
            for index in inner.indices {
                let character = inner[index]
                depth += nesting(of: character, after: previous)
                depth = max(depth, 0)
                if character == ",", depth == 0 {
                    result.append(inner[start ..< index])
                    start = inner.index(after: index)
                }
                previous = character
            }
            result.append(inner[start...])
            return result.filter { !$0.allSatisfy(\.isWhitespace) }
        }

        private static func nesting(of character: Character, after previous: Character?) -> Int {
            switch character {
            case "(", "[", "{", "<":
                1
            case ")", "]", "}":
                -1
            case ">":
                // `->` and `=>` are arrows, not closing angle brackets.
                previous == "-" || previous == "=" ? 0 : -1
            default:
                0
            }
        }

        private static func label(of segment: Substring) -> String? {
            let trimmed = segment.drop(while: \.isWhitespace)
            guard trimmed.first != "<" else { return nil }
            let label = trimmed.drop { !isIdentifierCharacter($0) }.prefix(while: isIdentifierCharacter)
            return label.isEmpty ? nil : String(label)
        }

        private static func isIdentifierCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_" || character == "$"
        }
    }
}
