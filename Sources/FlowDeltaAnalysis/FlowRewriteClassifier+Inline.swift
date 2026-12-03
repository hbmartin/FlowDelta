import FlowDeltaCore
import Foundation

extension FlowRewriteClassifier {
    /// A declaration `name = value` of one local.
    struct LocalDeclaration {
        let name: SyntaxNode
        let value: SyntaxNode
    }

    /// Marks an inlined local's removed declaration, or an extracted local's added one, and the statement that
    /// uses it, as rewrites. See the type's documentation for the conditions.
    func classifyMovedLocals(_ drafts: inout [NodeDraft], partners: DraftPartners, context: Context) {
        for index in drafts.indices where drafts[index].noise == nil {
            let draft = drafts[index]
            let onTarget: Bool
            let declaration: FlowNode
            switch (draft.state, draft.old, draft.new) {
            case let (.removed, old?, nil):
                (onTarget, declaration) = (false, old)
            case let (.added, nil, new?):
                (onTarget, declaration) = (true, new)
            default:
                continue
            }
            guard let use = movedLocalUse(of: declaration, onTarget: onTarget, partners: partners, context: context),
                  drafts[use].noise == nil
            else { continue }
            drafts[index].noise = .rewrite
            drafts[use].noise = .rewrite
        }
    }

    /// The draft index of the statement whose local `declaration` was inlined into or extracted from it.
    private func movedLocalUse(
        of declaration: FlowNode,
        onTarget: Bool,
        partners: DraftPartners,
        context: Context
    ) -> Int? {
        let graph = context.graph(onTarget: onTarget)
        let outgoing = graph.outgoing(from: declaration.id)
        guard declaration.kind == .basicBlock, !declaration.isStructural, outgoing.count == 1,
              let roots = context.noise.comparedSyntax(of: declaration, onTarget: onTarget), roots.count == 1,
              let local = context.grammar.localDeclaration(roots[0].node), context.grammar.isPure(local.value),
              let useNode = graph.nodes.first(where: { $0.id == outgoing[0].target }), !useNode.isStructural,
              graph.edges.filter({ $0.target == useNode.id }).count == 1,
              let useIndex = partners.index(of: useNode.id, onTarget: onTarget),
              partners.drafts[useIndex].state == .modified,
              let peer = onTarget ? partners.drafts[useIndex].old : partners.drafts[useIndex].new
        else { return nil }
        let name = RewriteGrammar.nameKey(local.name.text)
        let scan = context.scan(onTarget: onTarget)
        guard scan.bindingSites[local.name.id] == name, scan.occurrences(of: name) == 2,
              hasOneDataUse(of: name, from: declaration, at: useNode, data: context.data(onTarget: onTarget)),
              partners.counterparts(
                  of: graph.edges.filter { $0.target == declaration.id }.map(\.source),
                  onTarget: onTarget
              )
              == Set(context.graph(onTarget: !onTarget).edges.filter { $0.target == peer.id }.map(\.source)),
              let useRoots = context.noise.comparedSyntax(of: useNode, onTarget: onTarget),
              isSafeUse(of: name, in: useRoots.map(\.node), grammar: context.grammar)
        else { return nil }
        let substitution = RewriteEquivalence.Substitution(name: name, expression: local.value, isOld: !onTarget)
        let matched = onTarget
            ? rules(old: peer, new: useNode, substitution: substitution, context: context)
            : rules(old: useNode, new: peer, substitution: substitution, context: context)
        return matched?.contains(.substitution) == true ? useIndex : nil
    }

    /// Whether `name`'s only data edge from `declaration` goes to `use`. True when the side has no data flow.
    private func hasOneDataUse(of name: String, from declaration: FlowNode, at use: FlowNode, data: DataFlowGraph?)
        -> Bool
    {
        guard let data else { return true }
        let edges = data.edges.filter { RewriteGrammar.nameKey($0.symbol) == name && $0.definition == declaration.id }
        return edges.count == 1 && edges[0].use == use.id
    }

    /// Whether replacing the one use of `name` in `roots` with its value evaluates the value at the same moment:
    /// the use is not deferred or conditional, and nothing that acts runs before it (or anywhere, in Go).
    private func isSafeUse(of name: String, in roots: [SyntaxNode], grammar: RewriteGrammar) -> Bool {
        var paths: [[SyntaxNode]] = []
        for root in roots {
            collectPaths(to: name, from: root, prefix: [], variable: true, grammar: grammar, into: &paths)
        }
        guard paths.count == 1, let path = paths.first, let use = path.last else { return false }
        for (ancestor, child) in zip(path, path.dropFirst()) {
            if grammar.isScript, Self.changesScriptEvaluation(parent: ancestor, child: child) {
                return false
            }
            if RewriteGrammar.deferredKinds.contains(ancestor.kind) {
                return false
            }
            if let binary = grammar.binary(ancestor), RewriteGrammar.shortCircuitOperators.contains(binary.op),
               binary.right.id == child.id
            {
                return false
            }
            if ancestor.kind == "ternary_expression" || ancestor.kind == "conditional_expression",
               child.fieldName != "condition"
            {
                return false
            }
        }
        let onPath = Set(path.map(\.id))
        let offset = use.range.start.utf16Offset
        func actsFirst(_ node: SyntaxNode) -> Bool {
            let canCoerce = grammar.isScript && Self.canCoerceInScript(node, grammar: grammar)
            if !onPath.contains(node.id), grammar.hasEffect(node) || canCoerce,
               grammar.language == .go || node.range.start.utf16Offset < offset
            {
                return true
            }
            return node.children.contains(where: actsFirst)
        }
        return !roots.contains(where: actsFirst)
    }

    private static func changesScriptEvaluation(parent: SyntaxNode, child: SyntaxNode) -> Bool {
        switch (parent.kind, child.fieldName) {
        case ("call_expression", "function"):
            // A callee substitution can change the receiver or turn an indirect eval into a direct one.
            true
        case ("call_expression", "arguments"), ("subscript_expression", "index"):
            hasOptionalChain(parent)
        default:
            false
        }
    }

    private static func hasOptionalChain(_ node: SyntaxNode) -> Bool {
        if node.children.contains(where: { $0.kind == "optional_chain" || $0.kind == "?." }) {
            return true
        }
        return node.children.contains {
            ($0.fieldName == "function" || $0.fieldName == "object") && hasOptionalChain($0)
        }
    }

    private static func canCoerceInScript(_ node: SyntaxNode, grammar: RewriteGrammar) -> Bool {
        if node.kind == "unary_expression" {
            return ["+", "-", "~"].contains(node.firstChild(fieldName: "operator")?.text ?? "")
        }
        guard node.kind == "binary_expression", let op = grammar.binary(node)?.op else { return false }
        return !["===", "!==", "&&", "||", "??"].contains(op)
    }

    private func collectPaths(
        to name: String,
        from node: SyntaxNode,
        prefix: [SyntaxNode],
        variable: Bool,
        grammar: RewriteGrammar,
        into paths: inout [[SyntaxNode]]
    ) {
        let path = prefix + [node]
        if node.children.isEmpty {
            if variable, grammar.variableKinds.contains(node.kind), RewriteGrammar.nameKey(node.text) == name {
                paths.append(path)
            }
            return
        }
        var previous: SyntaxNode?
        for child in grammar.significantChildren(of: node) {
            let isName = grammar.isNameContext(child, in: node, after: previous)
            collectPaths(
                to: name, from: child, prefix: path, variable: variable && !isName, grammar: grammar, into: &paths
            )
            previous = child
        }
    }
}

extension RewriteGrammar {
    /// The local and value of a declaration of exactly one local with no type annotation: Swift's `let t = e` or
    /// `var t = e`, a script's `const`, `let` or `var t = e`, Go's `t := e`, or Python's `t = e`.
    func localDeclaration(_ statement: SyntaxNode) -> FlowRewriteClassifier.LocalDeclaration? {
        let children = significantChildren(of: statement)
        switch statement.kind {
        case "property_declaration":
            guard children.count == 4, children[0].kind == "value_binding_pattern", children[2].text == "=",
                  let name = only(children[1]), name.fieldName == "bound_identifier"
            else { return nil }
            return FlowRewriteClassifier.LocalDeclaration(name: name, value: children[3])
        case "lexical_declaration", "variable_declaration":
            let declarators = children.filter { $0.kind == "variable_declarator" }
            guard declarators.count == 1, children.count == (children.last?.text == ";" ? 3 : 2) else { return nil }
            return binding(in: declarators[0], operator: "=")
        case "short_var_declaration":
            guard children.count == 3, children[1].text == ":=", let name = only(children[0]),
                  let value = only(children[2])
            else { return nil }
            return variableKinds.contains(name.kind)
                ? FlowRewriteClassifier.LocalDeclaration(name: name, value: value) : nil
        case "expression_statement":
            return children.count == 1 && language == .python ? binding(in: children[0], operator: "=") : nil
        case "assignment":
            return language == .python ? binding(in: statement, operator: "=") : nil
        default:
            return nil
        }
    }

    /// `name op value` with a variable name.
    private func binding(in node: SyntaxNode, operator op: String) -> FlowRewriteClassifier.LocalDeclaration? {
        let children = significantChildren(of: node)
        guard children.count == 3, children[1].text == op, children[0].children.isEmpty,
              variableKinds.contains(children[0].kind)
        else { return nil }
        return FlowRewriteClassifier.LocalDeclaration(name: children[0], value: children[2])
    }

    /// The only significant child of `node`.
    private func only(_ node: SyntaxNode) -> SyntaxNode? {
        let children = significantChildren(of: node)
        return children.count == 1 ? children[0] : nil
    }
}
