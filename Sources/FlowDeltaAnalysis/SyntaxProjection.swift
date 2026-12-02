import FlowDeltaCore
import Foundation

/// Which root classes of one graph own each syntax node of the entity's body. A class owns its roots and every
/// syntax node below them, except where a deeper syntax node is itself some class's root; there the deeper classes
/// take over. A header node rooted at a condition therefore owns the condition's subexpressions, and a statement
/// owns its own syntax but not a nested statement's.
struct SyntaxOwnership {
    /// The nodes grouped by their syntax roots, kind and role.
    let classes: RootClasses
    /// The classes owning each syntax ID.
    let owners: [StableID: [Int]]
    /// The syntax IDs some flow node is rooted at.
    let roots: Set<StableID>
    /// The owned syntax nodes that are named leaves, such as identifiers and literals, as opposed to keywords and
    /// punctuation.
    let namedLeaves: Set<StableID>
    /// The parent of each syntax node in the entity's body.
    let parents: [StableID: StableID]
    /// The number of syntax nodes each class owns, by class.
    let sizes: [Int]

    init(graph: ControlFlowGraph, body: SyntaxNode?) {
        let classes = RootClasses(graph: graph)
        var roots: [StableID: [Int]] = [:]
        for (number, members) in classes.members.enumerated() {
            for id in Set(graph.nodes[members[0]].syntaxIDs).sorted() {
                roots[id, default: []].append(number)
            }
        }
        var owners: [StableID: [Int]] = [:]
        var namedLeaves: Set<StableID> = []
        var parents: [StableID: StableID] = [:]
        var sizes = Array(repeating: 0, count: classes.members.count)
        var pending: [(syntax: SyntaxNode, inherited: [Int])] = body.map { [($0, [])] } ?? []
        while let (syntax, inherited) = pending.popLast() {
            let own = roots[syntax.id] ?? inherited
            if !own.isEmpty {
                owners[syntax.id] = own
                for number in own {
                    sizes[number] += 1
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
        // A root outside the body, as in a graph built without one, still belongs to its own classes.
        for (id, numbers) in roots where owners[id] == nil {
            owners[id] = numbers
            for number in numbers {
                sizes[number] += 1
            }
        }
        self.classes = classes
        self.owners = owners
        self.parents = parents
        self.namedLeaves = namedLeaves
        self.roots = Set(roots.keys)
        self.sizes = sizes
    }
}

/// Which old and new root classes a syntax mapping links, with how much syntax each linked pair shares.
///
/// A mapping between the two classes' own roots is a root link, and always links them. Without one, the mapped
/// syntax must make up at least half of the two classes' syntax together (a Dice coefficient of 0.5, GumTree's own
/// bar for matching containers) and include a named leaf, such as an identifier or literal. That pairs a condition
/// with the same condition without its parentheses, or a call with the same call wrapped in a closure, but not two
/// statements that share one argument, or keywords such as `try` alone.
///
/// Linking classes rather than nodes costs one link per mapped syntax node however many copies of a `defer` or
/// `finally` body share its roots.
struct SyntaxProjection {
    /// An old class and a new class.
    struct Link: Hashable, Comparable {
        let old: Int
        let new: Int

        static func < (lhs: Link, rhs: Link) -> Bool {
            (lhs.old, lhs.new) < (rhs.old, rhs.new)
        }
    }

    let old: RootClasses
    let new: RootClasses
    /// The linked pairs, sorted.
    let links: [Link]
    /// The number of mapped syntax nodes each linked pair shares.
    let weights: [Link: Int]
    /// The number of those mappings that link the pair's roots.
    let rootLinks: [Link: Int]
    /// The highest confidence among the mappings that link each pair.
    let scores: [Link: Double]

    init(mappings: [SyntaxMapping], old: SyntaxOwnership, new: SyntaxOwnership) {
        var weights: [Link: Int] = [:]
        var rootLinks: [Link: Int] = [:]
        var namedLeafLinks: Set<Link> = []
        var scores: [Link: Double] = [:]
        for mapping in mappings {
            guard let oldOwners = old.owners[mapping.oldID], let newOwners = new.owners[mapping.newID] else { continue }
            let linksRoots = old.roots.contains(mapping.oldID) && new.roots.contains(mapping.newID)
            let linksNamedLeaf = old.namedLeaves.contains(mapping.oldID)
            for oldClass in oldOwners {
                for newClass in newOwners {
                    let link = Link(old: oldClass, new: newClass)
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
        self.old = old.classes
        self.new = new.classes
        self.weights = weights
        self.rootLinks = rootLinks
        self.scores = scores
    }
}

/// The links projection could act on, by class: those between classes whose nodes could pair and that each still
/// had an unpaired node when projection began. Step 4 counts only these as evidence against pairing by ID.
struct ProjectionCandidates {
    private let classes: (old: RootClasses, new: RootClasses)
    private let newByOld: [Int: Set<Int>]
    private let oldByNew: [Int: Set<Int>]

    init(_ links: [SyntaxProjection.Link], old: RootClasses, new: RootClasses) {
        classes = (old, new)
        var newByOld: [Int: Set<Int>] = [:]
        var oldByNew: [Int: Set<Int>] = [:]
        for link in links {
            newByOld[link.old, default: []].insert(link.new)
            oldByNew[link.new, default: []].insert(link.old)
        }
        self.newByOld = newByOld
        self.oldByNew = oldByNew
    }

    /// Whether the old node's class links to another new class, or another old class links to the new node's.
    func contradicts(old oldIndex: Int, new newIndex: Int) -> Bool {
        let oldClass = classes.old.classOf[oldIndex]
        let newClass = classes.new.classOf[newIndex]
        if let oldClass, newByOld[oldClass, default: []].contains(where: { $0 != newClass }) {
            return true
        }
        if let newClass, oldByNew[newClass, default: []].contains(where: { $0 != oldClass }) {
            return true
        }
        return false
    }
}
