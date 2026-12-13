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
              context.grammar.language != .rust || context.rustPrimitive(local.value, onTarget: onTarget) != nil,
              let useNode = graph.nodes[outgoing[0].target], !useNode.isStructural,
              graph.incoming(to: useNode.id).count == 1,
              let useIndex = partners.index(of: useNode.id, onTarget: onTarget),
              partners.drafts[useIndex].state == .modified,
              let peer = onTarget ? partners.drafts[useIndex].old : partners.drafts[useIndex].new
        else { return nil }
        let name = context.grammar.nameKey(local.name.text)
        let scan = context.scan(onTarget: onTarget)
        guard scan.bindingSites[local.name.id] == name, !scan.nonLocalNames.contains(name),
              scan.occurrences(of: name) == 2,
              hasOneDataUse(of: name, from: declaration, at: useNode, context: context, onTarget: onTarget),
              partners.counterparts(of: graph.incoming(to: declaration.id).map(\.source), onTarget: onTarget)
              == Set(context.graph(onTarget: !onTarget).incoming(to: peer.id).map(\.source)),
              let useRoots = context.noise.comparedSyntax(of: useNode, onTarget: onTarget),
              let use = LocalUse(of: name, in: useRoots.map(\.node), grammar: context.grammar),
              use.keepsBehavior(inlining: local, scan: scan)
        else { return nil }
        let substitution = RewriteEquivalence.Substitution(name: name, expression: local.value, isOld: !onTarget)
        let matched = onTarget
            ? rules(old: peer, new: useNode, substitution: substitution, context: context)
            : rules(old: useNode, new: peer, substitution: substitution, context: context)
        return matched?.contains(.substitution) == true ? useIndex : nil
    }

    /// Whether `name`'s only data edge from `declaration` goes to `use`. False when the side has no data flow, which
    /// leaves the uses unknown.
    private func hasOneDataUse(
        of name: String,
        from declaration: FlowNode,
        at use: FlowNode,
        context: Context,
        onTarget: Bool
    ) -> Bool {
        guard let edges = context.dataEdges(from: declaration.id, onTarget: onTarget)?
            .filter({ context.grammar.nameKey($0.symbol) == name })
        else { return false }
        return edges.count == 1 && edges[0].use == use.id
    }
}

extension RewriteGrammar {
    /// The local and value of a declaration of exactly one local with no type annotation: Swift's `let t = e`, a
    /// script's `const`, `let` or `var t = e`, Go's `t := e`, Python's `t = e`, or Rust's `let t = e;`. A Swift `var`
    /// and a Rust `let mut` are left out: they are declared to be changed, and a changed copy of a value is not the
    /// value.
    func localDeclaration(_ statement: SyntaxNode) -> FlowRewriteClassifier.LocalDeclaration? {
        let children = significantChildren(of: statement)
        switch statement.kind {
        case "property_declaration":
            guard children.count == 4, children[0].kind == "value_binding_pattern",
                  children[0].firstChild(fieldName: "mutability")?.text == "let", children[2].text == "=",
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
        case "let_declaration":
            // Rust's `let t = e;`, without `mut`, a type, or an `else`.
            guard statement.firstChild(fieldName: "type") == nil, statement.firstChild(fieldName: "alternative") == nil,
                  !statement.children.contains(where: { $0.kind == "mutable_specifier" }),
                  let name = statement.firstChild(fieldName: "pattern"), variableKinds.contains(name.kind),
                  let value = statement.firstChild(fieldName: "value")
            else { return nil }
            return FlowRewriteClassifier.LocalDeclaration(name: name, value: value)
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
