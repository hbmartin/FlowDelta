import FlowDeltaCore
import FlowDeltaParse
import Foundation

/// Marks the changes of one function that rewrite code into an equivalent form as `.rewrite` noise.
///
/// It runs once per function, after nodes are paired and classified and before any causality, and only reads the
/// function's bodies, graphs, data flow and syntax mapping, so the result is deterministic. It recognizes:
/// - **Compound assignment.** `x op= e` for `x = x op e`, for `+ - * / % & | ^ << >>`, where `x` is a variable or a
///   member chain on one where the language permits it, and `e` is the same expression, alone or in parentheses. The
///   operand order stays as written, so `x = e - x` is not `x -= e`, and `x = e + x` is not `x += e` either,
///   because `+` joins strings. In Swift and Go `e` must be pure, because `x op= e` may read `x` after `e` runs;
///   JavaScript and TypeScript read `x` first either way. Python is left out: `x += e` mutates a list in place.
/// - **Commuted comparison.** `a < b` for `b > a`, `<=` for `>=`, and `==`, `!=`, `===` or `!==` with its operands
///   swapped, when reading the operands in the other order preserves evaluation and comparison dispatch. In Python
///   only two literals of one kind qualify: `a < b` asks `a.__lt__` first and `b > a` asks `b.__gt__`, and either
///   may be defined alone or differently.
/// - **Consistent local rename.** Statements equal under the function's `LocalRenameMap`.
/// - **Inlined or extracted local.** A declaration `t = e` of a pure `e` (Swift's `let`, not `var`) whose one use,
///   as data flow shows, is in the statement right after it (its only successor, which has no other predecessor)
///   is removed and `t` replaced there by `e` or `(e)`, or the reverse. Both the declaration and the use are
///   rewrites. The use must only read `t`, run exactly when the declaration would have, after nothing that acts,
///   where `e`'s names mean the same; `LocalUse` lists the conditions.
///
/// A modified node is a rewrite only when every pair of its compared syntax trees is equivalent under these rules
/// and at least one rule was needed; anything else keeps its classification.
///
/// The rules read syntax, not types, so they assume operators keep their conventional meaning:
/// - a Swift `op=` does what `op` and `=` do. A class can overload `+=` to mutate its instance in place while `+`
///   makes a new one, and then `x = x + e` and `x += e` differ for other references to `x`;
/// - a Swift or script comparison and its mirror agree: `a < b` is `b > a`, which holds for `Comparable`'s
///   defaults and for numbers and strings, but not for a type that defines both operators inconsistently;
/// - script operands convert without effects. `a < b` converts `a` first and `b > a` converts `b` first, which
///   differs only when `valueOf` or `toString` acts;
/// - outside JavaScript and TypeScript, which count a member read as an effect, a member read in an inlined value
///   has no effect, so a getter runs the same either way. The use rules keep it at the same moment, but a getter
///   that depends on the order of other reads in the statement could still tell.
struct FlowRewriteClassifier {
    /// How the function's locals were renamed; data edges compare their symbols through it.
    let renames: LocalRenameMap
    let context: Context?

    /// What the rules read, when both sides of the function can be compared.
    struct Context {
        let grammar: RewriteGrammar
        let noise: FlowNoiseClassifier
        let oldGraph: GraphIndex
        let newGraph: GraphIndex
        /// Each side's data edges by their definition, or nil when the side has no data flow.
        let oldData: [StableID: [DataFlowEdge]]?
        let newData: [StableID: [DataFlowEdge]]?
        let oldScan: RewriteBodyScan
        let newScan: RewriteBodyScan
        let oldParameters: Set<String>
        let newParameters: Set<String>
        let oldRustParameterTypes: [String: String]
        let newRustParameterTypes: [String: String]

        func graph(onTarget: Bool) -> GraphIndex {
            onTarget ? newGraph : oldGraph
        }

        func scan(onTarget: Bool) -> RewriteBodyScan {
            onTarget ? newScan : oldScan
        }

        /// The data edges from the definition `id`, or nil when the side has no data flow.
        func dataEdges(from id: StableID, onTarget: Bool) -> [DataFlowEdge]? {
            (onTarget ? newData : oldData).map { $0[id] ?? [] }
        }

        func isLocal(_ node: SyntaxNode, onTarget: Bool) -> Bool {
            let name = grammar.nameKey(node.text)
            let parameters = onTarget ? newParameters : oldParameters
            let offset = node.range.start.utf16Offset
            let bodyScan = scan(onTarget: onTarget)
            guard !bodyScan.hasDynamicScope else { return false }
            return parameters.contains(name) || bodyScan.bindings[name, default: []]
                .contains { $0.covers(offset) }
        }

        func rustPrimitive(_ node: SyntaxNode, onTarget: Bool) -> String? {
            let parameterTypes = onTarget ? newRustParameterTypes : oldRustParameterTypes
            let scan = scan(onTarget: onTarget)
            return grammar.rustPrimitive(of: node) { identifier in
                let name = grammar.nameKey(identifier.text)
                let offset = identifier.range.start.utf16Offset
                guard !scan.hasDynamicScope, !scan.bindings[name, default: []].contains(where: { $0.covers(offset) })
                else { return nil }
                return parameterTypes[name]
            }
        }
    }

    /// A flow graph's nodes and edges by node ID, built once so each rule reads a node's neighbors in constant time.
    struct GraphIndex {
        private(set) var nodes: [StableID: FlowNode] = [:]
        private(set) var outgoing: [StableID: [FlowEdge]] = [:]
        private(set) var incoming: [StableID: [FlowEdge]] = [:]

        init(_ graph: ControlFlowGraph) {
            for node in graph.nodes where nodes[node.id] == nil {
                nodes[node.id] = node
            }
            for edge in graph.edges {
                outgoing[edge.source, default: []].append(edge)
                incoming[edge.target, default: []].append(edge)
            }
        }

        func outgoing(from id: StableID) -> [FlowEdge] {
            outgoing[id] ?? []
        }

        func incoming(to id: StableID) -> [FlowEdge] {
            incoming[id] ?? []
        }
    }

    init(
        entityChange: EntityChange,
        editScript: EditScript?,
        oldGraph: ControlFlowGraph?,
        newGraph: ControlFlowGraph?,
        oldDataGraph: DataFlowGraph?,
        newDataGraph: DataFlowGraph?,
        noise: FlowNoiseClassifier
    ) {
        guard let old = entityChange.old, let new = entityChange.new, let oldGraph, let newGraph,
              !old.body.hasError, !new.body.hasError, let language = SourceLanguage(path: new.path)
        else {
            renames = .empty
            context = nil
            return
        }
        let grammar = RewriteGrammar(language: language)
        let oldScan = RewriteBodyScan(body: old.body, grammar: grammar)
        let newScan = RewriteBodyScan(body: new.body, grammar: grammar)
        let mappings = Dictionary(
            (editScript?.mappings ?? []).map { ($0.oldID, $0.newID) },
            uniquingKeysWith: { first, _ in first }
        )
        renames = LocalRenameMap(
            old: oldScan,
            new: newScan,
            mappings: mappings,
            parameters: Self.parameterNames(of: old, grammar: grammar)
                .union(Self.parameterNames(of: new, grammar: grammar))
        )
        context = Context(
            grammar: grammar,
            noise: noise,
            oldGraph: GraphIndex(oldGraph),
            newGraph: GraphIndex(newGraph),
            oldData: oldDataGraph.map { Dictionary(grouping: $0.edges, by: \.definition) },
            newData: newDataGraph.map { Dictionary(grouping: $0.edges, by: \.definition) },
            oldScan: oldScan,
            newScan: newScan,
            oldParameters: Set((old.parameterNames ?? []).map(grammar.nameKey)),
            newParameters: Set((new.parameterNames ?? []).map(grammar.nameKey)),
            oldRustParameterTypes: grammar.rustParameterTypes(of: old),
            newRustParameterTypes: grammar.rustParameterTypes(of: new)
        )
    }

    /// The entity's parameter names, and every word of the parameter clause in its qualified name, which covers
    /// the languages whose entities do not list their parameters, as name keys. Extra words only rule out more
    /// renames.
    static func parameterNames(of entity: SourceEntity, grammar: RewriteGrammar) -> Set<String> {
        var result = entity.parameterNames ?? []
        let name = entity.qualifiedName
        if let opening = name.firstIndex(of: "("), let closing = name.lastIndex(of: ")"), opening < closing {
            let clause = name[name.index(after: opening) ..< closing]
            let words = clause.split { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }
            result += words.map(String.init)
        }
        return Set(result.map(grammar.nameKey))
    }

    /// Sets `noise = .rewrite` on the drafts whose change is an equivalent rewrite.
    func classify(_ drafts: inout [NodeDraft]) {
        guard let context else { return }
        for index in drafts.indices where drafts[index].state == .modified && drafts[index].noise == nil {
            guard let old = drafts[index].old, let new = drafts[index].new, old.kind == new.kind,
                  !old.isStructural, !new.isStructural,
                  rules(old: old, new: new, substitution: nil, context: context)?.isEmpty == false
            else { continue }
            drafts[index].noise = .rewrite
        }
        let partners = DraftPartners(drafts)
        classifyMovedLocals(&drafts, partners: partners, context: context)
        classifyReplacedStatements(&drafts, partners: partners, context: context)
    }

    /// The rules that make a paired node's old and new syntax equivalent, or nil when they are not.
    func rules(
        old: FlowNode,
        new: FlowNode,
        substitution: RewriteEquivalence.Substitution?,
        context: Context
    ) -> RewriteEquivalence.Rules? {
        guard let before = context.noise.comparedSyntax(of: old, onTarget: false),
              let after = context.noise.comparedSyntax(of: new, onTarget: true),
              !before.isEmpty, before.count == after.count
        else { return nil }
        let equivalence = RewriteEquivalence(
            grammar: context.grammar,
            renames: renames,
            oldLocal: { context.isLocal($0, onTarget: false) },
            newLocal: { context.isLocal($0, onTarget: true) },
            oldRustPrimitive: { context.rustPrimitive($0, onTarget: false) },
            newRustPrimitive: { context.rustPrimitive($0, onTarget: true) },
            substitution: substitution
        )
        var result: RewriteEquivalence.Rules = []
        for (lhs, rhs) in zip(before, after) {
            guard let rules = equivalence.compare(lhs.node, rhs.node) else { return nil }
            result.formUnion(rules)
        }
        return result
    }
}

/// The drafts by node ID on each side, and the nodes each pairs with. A snapshot: states and pairs do not change
/// while rewrites are classified, only noise does.
struct DraftPartners {
    let drafts: [NodeDraft]
    private let indexByOld: [StableID: Int]
    private let indexByNew: [StableID: Int]

    init(_ drafts: [NodeDraft]) {
        self.drafts = drafts
        var indexByOld: [StableID: Int] = [:]
        var indexByNew: [StableID: Int] = [:]
        for (index, draft) in drafts.enumerated() {
            if let old = draft.old, indexByOld[old.id] == nil {
                indexByOld[old.id] = index
            }
            if let new = draft.new, indexByNew[new.id] == nil {
                indexByNew[new.id] = index
            }
        }
        self.indexByOld = indexByOld
        self.indexByNew = indexByNew
    }

    func index(of id: StableID, onTarget: Bool) -> Int? {
        onTarget ? indexByNew[id] : indexByOld[id]
    }

    /// The node on the other side that the node `id` pairs with.
    func partner(of id: StableID, onTarget: Bool) -> FlowNode? {
        index(of: id, onTarget: onTarget).flatMap { onTarget ? drafts[$0].old : drafts[$0].new }
    }

    /// The other side's IDs of `ids`, or nil when one is unpaired.
    func counterparts(of ids: [StableID], onTarget: Bool) -> Set<StableID>? {
        var result: Set<StableID> = []
        for id in ids {
            guard let partner = partner(of: id, onTarget: onTarget) else { return nil }
            result.insert(partner.id)
        }
        return result
    }
}
