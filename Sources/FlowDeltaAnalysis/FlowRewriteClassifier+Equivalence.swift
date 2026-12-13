import FlowDeltaCore
import Foundation

/// Compares old and new syntax trees, allowing the rewrites that keep behavior. Two trees are equivalent when they
/// have the same kinds, leaves and shape, except where
/// - a local's name changes as `renames` says;
/// - `x op= e` stands for `x = x op e` (or `x = x op (e)`), `x` being a variable or a member chain on one (a local
///   in scripts), and `e` pure in Swift and Go;
/// - a comparison of two pure operands is written the other way round, `a < b` as `b > a` or `a == b` as `b == a`,
///   where that cannot change which user code runs: in Python only for two literals of one kind;
/// - `substitution` replaces a local with the expression it was bound to, alone or in parentheses.
///
/// Comments are skipped; literals compare by their scalars. The comparison returns the rules it needed, so equal trees
/// return an empty set and trees that differ otherwise return nil.
struct RewriteEquivalence {
    struct Rules: OptionSet, Hashable {
        let rawValue: Int
        static let rename = Rules(rawValue: 1 << 0)
        static let compoundAssignment = Rules(rawValue: 1 << 1)
        static let commutedComparison = Rules(rawValue: 1 << 2)
        static let substitution = Rules(rawValue: 1 << 3)
    }

    /// A local `name` on one side that the other side spells as `expression`, which comes from the local's side.
    struct Substitution {
        let name: String
        let expression: SyntaxNode
        /// Whether the local is on the old side (an inline) rather than the new side (an extract).
        let isOld: Bool
    }

    let grammar: RewriteGrammar
    let renames: LocalRenameMap
    let oldLocal: (SyntaxNode) -> Bool
    let newLocal: (SyntaxNode) -> Bool
    var oldRustPrimitive: (SyntaxNode) -> String? = { _ in nil }
    var newRustPrimitive: (SyntaxNode) -> String? = { _ in nil }
    var substitution: Substitution?

    private struct Pair {
        let old: SyntaxNode
        let new: SyntaxNode
        var variable = true
    }

    /// One way to match a pair. Every child pair has to match before this choice succeeds.
    private struct Choice {
        let pairs: [Pair]
        let rules: Rules
    }

    private enum Strategy: CaseIterable {
        case substitute, sameSyntax, compoundAssignment, commutedComparison
    }

    private struct Frame {
        let pair: Pair
        var strategies = Strategy.allCases[...]
        var alternatives: ArraySlice<Choice> = []
        var children: ArraySlice<Pair>?
        var rules: Rules = []
    }

    /// The rules that make `old` equivalent to `new`, or nil when they are not equivalent.
    func compare(_ old: SyntaxNode, _ new: SyntaxNode, variable: Bool = true) -> Rules? {
        var stack = [Frame(pair: Pair(old: old, new: new, variable: variable))]
        var childResult: Rules?
        while var frame = stack.popLast() {
            if frame.children != nil {
                if let childResult {
                    frame.rules.formUnion(childResult)
                } else {
                    frame.children = nil
                }
            }
            while frame.children == nil {
                if let choice = frame.alternatives.popFirst() {
                    frame.children = choice.pairs[...]
                    frame.rules = choice.rules
                } else if let strategy = frame.strategies.popFirst() {
                    frame.alternatives = choices(for: frame.pair, using: strategy)[...]
                } else {
                    break
                }
            }
            guard let remaining = frame.children else {
                childResult = nil
                continue
            }
            guard let next = remaining.first else {
                childResult = frame.rules
                continue
            }
            frame.children = remaining.dropFirst()
            stack.append(frame)
            stack.append(Frame(pair: next))
        }
        return childResult
    }

    private func choices(for pair: Pair, using strategy: Strategy) -> [Choice] {
        switch strategy {
        case .substitute: return substitutions(for: pair)
        case .sameSyntax: return sameSyntax(pair).map { [$0] } ?? []
        case .compoundAssignment, .commutedComparison:
            guard !isLiteral(pair), !pair.old.children.isEmpty, !pair.new.children.isEmpty else { return [] }
            if strategy == .compoundAssignment {
                return compoundAssignment(pair.old, pair.new)
            }
            return commutedComparison(pair.old, pair.new).map { [$0] } ?? []
        }
    }

    private func substitutions(for pair: Pair) -> [Choice] {
        guard pair.variable, let substitution else { return [] }
        let local = substitution.isOld ? pair.old : pair.new
        guard local.children.isEmpty, grammar.variableKinds.contains(local.kind),
              grammar.nameKey(local.text) == substitution.name
        else { return [] }
        let other = substitution.isOld ? pair.new : pair.old
        return ([other] + (grammar.parenthesized(other).map { [$0] } ?? [])).map { candidate in
            let comparison = substitution.isOld
                ? Pair(old: substitution.expression, new: candidate)
                : Pair(old: candidate, new: substitution.expression)
            return Choice(pairs: [comparison], rules: .substitution)
        }
    }

    private func isLiteral(_ pair: Pair) -> Bool {
        grammar.rules.literalKinds.contains(pair.old.kind) || grammar.rules.literalKinds.contains(pair.new.kind)
            || isOpaqueMacro(pair)
    }

    private func isOpaqueMacro(_ pair: Pair) -> Bool {
        grammar.language == .rust && (RewriteGrammar.opaqueRustMacroKinds.contains(pair.old.kind)
            || RewriteGrammar.opaqueRustMacroKinds.contains(pair.new.kind))
    }

    private func sameSyntax(_ pair: Pair) -> Choice? {
        let (old, new) = (pair.old, pair.new)
        if isOpaqueMacro(pair) {
            let before = FlowNoiseClassifier.opaqueMacroText(of: old, rules: grammar.rules)
            let after = FlowNoiseClassifier.opaqueMacroText(of: new, rules: grammar.rules)
            return old.kind == new.kind && before.utf8.elementsEqual(after.utf8) ? Choice(pairs: [], rules: []) : nil
        }
        if isLiteral(pair) {
            // By scalars: `String` equality would take `é` and `e` followed by U+0301 for one value.
            let before = FlowNoiseClassifier.literalToken(of: old).map { Array($0.unicodeScalars) }
            let after = FlowNoiseClassifier.literalToken(of: new).map { Array($0.unicodeScalars) }
            return old.kind == new.kind && before == after ? Choice(pairs: [], rules: []) : nil
        }
        if old.children.isEmpty || new.children.isEmpty {
            return compareLeaves(old, new, variable: pair.variable).map { Choice(pairs: [], rules: $0) }
        }
        guard old.kind == new.kind else { return nil }
        let oldChildren = grammar.significantChildren(of: old)
        let newChildren = grammar.significantChildren(of: new)
        guard oldChildren.count == newChildren.count else { return nil }
        var previous: SyntaxNode?
        let children = zip(oldChildren, newChildren).map { oldChild, newChild in
            let isName = grammar.isNameContext(oldChild, in: old, after: previous)
                || grammar.isLiteralKey(oldChild, in: old)
            previous = oldChild
            return Pair(old: oldChild, new: newChild, variable: pair.variable && !isName)
        }
        return Choice(pairs: children, rules: [])
    }

    private func compareLeaves(_ old: SyntaxNode, _ new: SyntaxNode, variable: Bool) -> Rules? {
        guard old.children.isEmpty, new.children.isEmpty, old.kind == new.kind else { return nil }
        // Keys compare by scalars; see `RewriteGrammar.nameKey`.
        let oldKey = grammar.nameKey(old.text)
        let newKey = grammar.nameKey(new.text)
        guard variable, grammar.variableKinds.contains(old.kind) else {
            return oldKey == newKey ? [] : nil
        }
        guard renames.maps(old.text, to: new.text) else { return nil }
        return oldKey == newKey ? [] : .rename
    }

    // MARK: Rules

    /// `x op= e` on one side and `x = x op e` on the other.
    private func compoundAssignment(_ old: SyntaxNode, _ new: SyntaxNode) -> [Choice] {
        guard let before = grammar.assignment(old), let after = grammar.assignment(new), before.op != after.op
        else { return [] }
        if after.op == "=", before.op.hasSuffix("=") {
            return expansion(of: before, as: after, compoundIsOld: true)
        }
        if before.op == "=", after.op.hasSuffix("=") {
            return expansion(of: after, as: before, compoundIsOld: false)
        }
        return []
    }

    private func expansion(
        of compound: RewriteGrammar.Assignment,
        as plain: RewriteGrammar.Assignment,
        compoundIsOld: Bool
    ) -> [Choice] {
        let op = String(compound.op.dropLast())
        // Swift and Go may read the target after the value runs, so an impure value could change what it reads.
        let readsTargetFirst = grammar.language == .javascript || grammar.language == .typescript
        guard RewriteGrammar.compoundOperators.contains(op), grammar.isPlainTarget(compound.target),
              readsTargetFirst || grammar.isPure(compound.value),
              let binary = grammar.binary(grammar.parenthesized(plain.value) ?? plain.value), binary.op == op
        else { return [] }
        if grammar.isScript {
            let compoundLocal = compoundIsOld ? oldLocal : newLocal
            let plainLocal = compoundIsOld ? newLocal : oldLocal
            guard compound.target.kind == "identifier", plain.target.kind == "identifier",
                  compoundLocal(compound.target), plainLocal(plain.target)
            else { return [] }
        }
        func oriented(_ compoundSide: SyntaxNode, _ plainSide: SyntaxNode) -> Pair {
            compoundIsOld ? Pair(old: compoundSide, new: plainSide) : Pair(old: plainSide, new: compoundSide)
        }
        let target = oriented(compound.target, plain.target)
        let operand = oriented(compound.target, binary.left)
        var values = [oriented(compound.value, binary.right)]
        if let right = grammar.parenthesized(binary.right) {
            values.append(oriented(compound.value, right))
        }
        if let value = grammar.parenthesized(compound.value) {
            values.append(oriented(value, binary.right))
        }
        return values.map { Choice(pairs: [target, operand, $0], rules: .compoundAssignment) }
    }

    /// `a < b` on one side and `b > a` on the other, or `==`/`!=` with its operands swapped.
    private func commutedComparison(_ old: SyntaxNode, _ new: SyntaxNode) -> Choice? {
        guard let before = grammar.binary(old), let after = grammar.binary(new),
              RewriteGrammar.mirroredComparisons[before.op] == after.op,
              allowsComparison(before, isLocal: oldLocal), allowsComparison(after, isLocal: newLocal)
        else { return nil }
        if grammar.language == .rust {
            guard let type = oldRustPrimitive(before.left), type == oldRustPrimitive(before.right),
                  type == newRustPrimitive(after.left), type == newRustPrimitive(after.right)
            else { return nil }
        }
        return Choice(
            pairs: [Pair(old: before.left, new: after.right), Pair(old: before.right, new: after.left)],
            rules: .commutedComparison
        )
    }

    private func allowsComparison(_ comparison: RewriteGrammar.Binary, isLocal: (SyntaxNode) -> Bool) -> Bool {
        let operands = [comparison.left, comparison.right]
        guard operands.allSatisfy(grammar.isPure) else { return false }
        guard grammar.isScript || grammar.language == .python else { return true }
        if grammar.isScript, comparison.op == "===" || comparison.op == "!==" {
            return operands.allSatisfy { operand in
                let node = grammar.parenthesized(operand) ?? operand
                return grammar.scalarKind(node) != nil || node.kind == "identifier" && isLocal(node)
            }
        }
        guard let kind = grammar.scalarKind(comparison.left) else { return false }
        // Python's ordering error for None and complex numbers names the operator, which the mirror changes.
        if grammar.language == .python, kind == "none" || kind == "imaginary",
           comparison.op != "==", comparison.op != "!="
        {
            return false
        }
        return grammar.scalarKind(comparison.right) == kind
    }
}
