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
///   because `+` joins strings. Python is left out: `x += e` mutates a list in place.
/// - **Commuted comparison.** `a < b` for `b > a`, `<=` for `>=`, and `==`, `!=`, `===` or `!==` with its operands
///   swapped, when reading the operands in the other order preserves evaluation and comparison dispatch.
/// - **Consistent local rename.** Statements equal under the function's `LocalRenameMap`.
/// - **Inlined or extracted local.** A declaration `t = e` of a pure `e` whose one use is in the statement right
///   after it (its only successor, which has no other predecessor) is removed and `t` replaced there by `e` or
///   `(e)`, or the reverse. Both the declaration and the use are rewrites. The use must not move `e` past an
///   effect: nothing before `t` in the statement (anything at all in Go, which leaves operand order open) may call,
///   assign or otherwise act, and `t` may not sit in a closure, a comprehension, the right of `&&`, `||` or `??`, or
///   a branch of a conditional expression.
///
/// A modified node is a rewrite only when every pair of its compared syntax trees is equivalent under these rules
/// and at least one rule was needed; anything else keeps its classification.
struct FlowRewriteClassifier {
    /// How the function's locals were renamed; data edges compare their symbols through it.
    let renames: LocalRenameMap
    let context: Context?

    /// What the rules read, when both sides of the function can be compared.
    struct Context {
        let grammar: RewriteGrammar
        let noise: FlowNoiseClassifier
        let oldGraph: ControlFlowGraph
        let newGraph: ControlFlowGraph
        let oldData: DataFlowGraph?
        let newData: DataFlowGraph?
        let oldScan: RewriteBodyScan
        let newScan: RewriteBodyScan
        let oldParameters: Set<String>
        let newParameters: Set<String>

        func graph(onTarget: Bool) -> ControlFlowGraph {
            onTarget ? newGraph : oldGraph
        }

        func scan(onTarget: Bool) -> RewriteBodyScan {
            onTarget ? newScan : oldScan
        }

        func data(onTarget: Bool) -> DataFlowGraph? {
            onTarget ? newData : oldData
        }

        func isLocal(_ node: SyntaxNode, onTarget: Bool) -> Bool {
            let name = RewriteGrammar.nameKey(node.text)
            let parameters = onTarget ? newParameters : oldParameters
            let offset = node.range.start.utf16Offset
            let scan = scan(onTarget: onTarget)
            guard !scan.hasDynamicScope else { return false }
            return parameters.contains(name) || scan.bindings[name, default: []]
                .contains { $0.covers(offset) }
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
            parameters: Self.parameterNames(of: old).union(Self.parameterNames(of: new))
        )
        context = Context(
            grammar: grammar,
            noise: noise,
            oldGraph: oldGraph,
            newGraph: newGraph,
            oldData: oldDataGraph,
            newData: newDataGraph,
            oldScan: oldScan,
            newScan: newScan,
            oldParameters: Set((old.parameterNames ?? []).map(RewriteGrammar.nameKey)),
            newParameters: Set((new.parameterNames ?? []).map(RewriteGrammar.nameKey))
        )
    }

    /// The entity's parameter names, and every word of the parameter clause in its qualified name, which covers
    /// the languages whose entities do not list their parameters, as name keys. Extra words only rule out more
    /// renames.
    static func parameterNames(of entity: SourceEntity) -> Set<String> {
        var result = entity.parameterNames ?? []
        let name = entity.qualifiedName
        if let opening = name.firstIndex(of: "("), let closing = name.lastIndex(of: ")"), opening < closing {
            let clause = name[name.index(after: opening) ..< closing]
            let words = clause.split { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }
            result += words.map(String.init)
        }
        return Set(result.map(RewriteGrammar.nameKey))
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
