import FlowDeltaCore
import Foundation

/// The one-to-one node pairs the pairing ladder in `MatchedFlowDeltaBuilder.nodePairs` has made so far, and how
/// confident each is. Nodes are addressed by their index in their graph's `nodes`, which the graph sorts by source
/// order and then ID, so index order is a total order that no hashing affects.
struct NodePairing {
    let old: ControlFlowGraph
    let new: ControlFlowGraph
    let oldIndexByID: [StableID: Int]
    let newIndexByID: [StableID: Int]
    private(set) var newByOld: [Int: Int] = [:]
    private(set) var oldByNew: [Int: Int] = [:]
    private var confidenceByOld: [Int: MatchConfidence] = [:]

    init(old: ControlFlowGraph, new: ControlFlowGraph) {
        self.old = old
        self.new = new
        oldIndexByID = Self.indexByID(old)
        newIndexByID = Self.indexByID(new)
    }

    /// Whether a builder could have made the two nodes from the same statement: they are of the same kind, and
    /// either neither is synthesized or both were synthesized for the same role.
    static func canPair(_ old: FlowNode, _ new: FlowNode) -> Bool {
        old.kind == new.kind && old.synthesis?.role == new.synthesis?.role
    }

    func isPaired(old index: Int) -> Bool {
        newByOld[index] != nil
    }

    func isPaired(new index: Int) -> Bool {
        oldByNew[index] != nil
    }

    func confidence(ofOld index: Int) -> MatchConfidence? {
        confidenceByOld[index]
    }

    /// Pairs two nodes by index unless either is already paired.
    mutating func install(old oldIndex: Int, new newIndex: Int, confidence: MatchConfidence) {
        guard newByOld[oldIndex] == nil, oldByNew[newIndex] == nil else { return }
        newByOld[oldIndex] = newIndex
        oldByNew[newIndex] = oldIndex
        confidenceByOld[oldIndex] = confidence
    }

    /// Pairs two nodes by ID unless either is missing or already paired.
    mutating func install(old oldID: StableID, new newID: StableID, confidence: MatchConfidence) {
        guard let oldIndex = oldIndexByID[oldID], let newIndex = newIndexByID[newID] else { return }
        install(old: oldIndex, new: newIndex, confidence: confidence)
    }

    /// Every pair, in source order.
    var pairs: [NodePair] {
        old.nodes.indices.compactMap { oldIndex in
            guard let newIndex = newByOld[oldIndex], let confidence = confidenceByOld[oldIndex] else { return nil }
            return NodePair(old: old.nodes[oldIndex], new: new.nodes[newIndex], confidence: confidence)
        }
    }

    private static func indexByID(_ graph: ControlFlowGraph) -> [StableID: Int] {
        var result: [StableID: Int] = [:]
        for (index, node) in graph.nodes.enumerated() where result[node.id] == nil {
            result[node.id] = index
        }
        return result
    }
}

/// The flow nodes each syntax node of one side belongs to, for projecting syntax mappings onto flow nodes.
///
/// A flow node is rooted at its `syntaxIDs`. A syntax node belongs to the flow nodes rooted at it or, failing that,
/// at its nearest ancestor that roots any, so the header of a decision node counts with everything below it, and a
/// node that still spans its whole compound statement does not claim the statements lowered from its body.
struct SyntaxOwnership {
    /// Indices into the graph's nodes, ascending, by syntax ID.
    let owners: [StableID: [Int]]
    /// The syntax IDs some flow node is rooted at.
    let roots: Set<StableID>
    /// The owned syntax nodes that are named leaves, such as identifiers and literals, as opposed to keywords and
    /// punctuation.
    let namedLeaves: Set<StableID>
    /// The parent of each syntax node in the entity's body.
    let parents: [StableID: StableID]
    /// The number of syntax nodes each flow node owns, by node index.
    let sizes: [Int]

    init(graph: ControlFlowGraph, body: SyntaxNode?) {
        var roots: [StableID: [Int]] = [:]
        for (index, node) in graph.nodes.enumerated() {
            for id in node.syntaxIDs where roots[id]?.last != index {
                roots[id, default: []].append(index)
            }
        }
        var owners: [StableID: [Int]] = [:]
        var namedLeaves: Set<StableID> = []
        var parents: [StableID: StableID] = [:]
        var sizes = Array(repeating: 0, count: graph.nodes.count)
        var pending: [(syntax: SyntaxNode, inherited: [Int])] = body.map { [($0, [])] } ?? []
        while let (syntax, inherited) = pending.popLast() {
            let own = roots[syntax.id] ?? inherited
            if !own.isEmpty {
                owners[syntax.id] = own
                for index in own {
                    sizes[index] += 1
                }
                if syntax.isNamed, syntax.children.isEmpty {
                    namedLeaves.insert(syntax.id)
                }
            }
            for child in syntax.children {
                parents[child.id] = syntax.id
                pending.append((child, own))
            }
        }
        // A root outside the body, as in a graph built without one, still belongs to its own nodes.
        for (id, indices) in roots where owners[id] == nil {
            owners[id] = indices
            for index in indices {
                sizes[index] += 1
            }
        }
        self.owners = owners
        self.parents = parents
        self.namedLeaves = namedLeaves
        self.roots = Set(roots.keys)
        self.sizes = sizes
    }
}

/// Which old and new nodes a syntax mapping links, by node index, with how much syntax each linked pair shares.
///
/// A mapping between the two nodes' own roots is a root link, and always links them. Without one, the mapped syntax
/// must make up at least half of the two nodes' syntax together (a Dice coefficient of 0.5, GumTree's own bar for
/// matching containers) and include a named leaf, such as an identifier or literal. That pairs a condition with the
/// same condition without its parentheses, or a call with the same call wrapped in a closure, but not two statements
/// that share one argument, or keywords such as `try` alone.
struct SyntaxProjection {
    struct Link: Hashable, Comparable {
        let old: Int
        let new: Int

        static func < (lhs: Link, rhs: Link) -> Bool {
            (lhs.old, lhs.new) < (rhs.old, rhs.new)
        }
    }

    /// The linked pairs, sorted.
    let links: [Link]
    /// The number of mapped syntax nodes each linked pair shares.
    let weights: [Link: Int]
    /// The number of those mappings that link the pair's roots.
    let rootLinks: [Link: Int]
    /// The highest confidence among the mappings that link each pair.
    let scores: [Link: Double]
    private let newByOld: [Int: Set<Int>]
    private let oldByNew: [Int: Set<Int>]

    init(mappings: [SyntaxMapping], old: SyntaxOwnership, new: SyntaxOwnership) {
        var weights: [Link: Int] = [:]
        var rootLinks: [Link: Int] = [:]
        var namedLeafLinks: Set<Link> = []
        var scores: [Link: Double] = [:]
        for mapping in mappings {
            guard let oldOwners = old.owners[mapping.oldID], let newOwners = new.owners[mapping.newID] else { continue }
            let linksRoots = old.roots.contains(mapping.oldID) && new.roots.contains(mapping.newID)
            let linksNamedLeaf = old.namedLeaves.contains(mapping.oldID)
            for oldIndex in oldOwners {
                for newIndex in newOwners {
                    let link = Link(old: oldIndex, new: newIndex)
                    weights[link, default: 0] += 1
                    if linksRoots {
                        rootLinks[link, default: 0] += 1
                    }
                    if linksNamedLeaf {
                        namedLeafLinks.insert(link)
                    }
                    scores[link] = max(scores[link] ?? 0, mapping.confidence.score)
                }
            }
        }
        links = weights.filter { link, weight in
            // 2 × shared ÷ (old size + new size) ≥ 0.5, in integers.
            rootLinks[link] != nil
                || (namedLeafLinks.contains(link) && 4 * weight >= old.sizes[link.old] + new.sizes[link.new])
        }.keys.sorted()
        var newByOld: [Int: Set<Int>] = [:]
        var oldByNew: [Int: Set<Int>] = [:]
        for link in links {
            newByOld[link.old, default: []].insert(link.new)
            oldByNew[link.new, default: []].insert(link.old)
        }
        self.weights = weights
        self.rootLinks = rootLinks
        self.scores = scores
        self.newByOld = newByOld
        self.oldByNew = oldByNew
    }

    /// Whether the old node links to some other new node, or some other old node links to the new node.
    func contradicts(old oldIndex: Int, new newIndex: Int) -> Bool {
        newByOld[oldIndex, default: []].contains { $0 != newIndex }
            || oldByNew[newIndex, default: []].contains { $0 != oldIndex }
    }
}
