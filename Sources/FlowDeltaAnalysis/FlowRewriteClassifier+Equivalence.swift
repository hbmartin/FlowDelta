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
    var substitution: Substitution?

    /// The rules that make `old` equivalent to `new`, or nil when they are not equivalent.
    func compare(_ old: SyntaxNode, _ new: SyntaxNode, variable: Bool = true) -> Rules? {
        if variable, let substitution, let rules = substitute(substitution, old, new) {
            return rules
        }
        let rules = grammar.rules
        if rules.literalKinds.contains(old.kind) || rules.literalKinds.contains(new.kind) {
            // By scalars: `String` equality would take `é` and `e` followed by U+0301 for one value.
            let before = FlowNoiseClassifier.literalToken(of: old).map { Array($0.unicodeScalars) }
            let after = FlowNoiseClassifier.literalToken(of: new).map { Array($0.unicodeScalars) }
            return old.kind == new.kind && before == after ? [] : nil
        }
        if old.children.isEmpty || new.children.isEmpty {
            return compareLeaves(old, new, variable: variable)
        }
        if let structural = compareChildren(old, new, variable: variable) {
            return structural
        }
        return compoundAssignment(old, new) ?? commutedComparison(old, new)
    }

    private func substitute(_ substitution: Substitution, _ old: SyntaxNode, _ new: SyntaxNode) -> Rules? {
        let local = substitution.isOld ? old : new
        guard local.children.isEmpty, grammar.variableKinds.contains(local.kind),
              grammar.nameKey(local.text) == substitution.name
        else { return nil }
        let other = substitution.isOld ? new : old
        for candidate in [other] + (grammar.parenthesized(other).map { [$0] } ?? []) {
            let matched = substitution.isOld
                ? compare(substitution.expression, candidate)
                : compare(candidate, substitution.expression)
            if let matched {
                return matched.union(.substitution)
            }
        }
        return nil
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

    private func compareChildren(_ old: SyntaxNode, _ new: SyntaxNode, variable: Bool) -> Rules? {
        guard old.kind == new.kind else { return nil }
        let oldChildren = grammar.significantChildren(of: old)
        let newChildren = grammar.significantChildren(of: new)
        guard oldChildren.count == newChildren.count else { return nil }
        var result: Rules = []
        var previous: SyntaxNode?
        for (oldChild, newChild) in zip(oldChildren, newChildren) {
            let isName = grammar.isNameContext(oldChild, in: old, after: previous)
                || grammar.isLiteralKey(oldChild, in: old)
            guard let rules = compare(oldChild, newChild, variable: variable && !isName) else { return nil }
            result.formUnion(rules)
            previous = oldChild
        }
        return result
    }

    // MARK: Rules

    /// `x op= e` on one side and `x = x op e` on the other.
    private func compoundAssignment(_ old: SyntaxNode, _ new: SyntaxNode) -> Rules? {
        guard let before = grammar.assignment(old), let after = grammar.assignment(new), before.op != after.op
        else { return nil }
        if after.op == "=", before.op.hasSuffix("=") {
            return expansion(of: before, as: after, compoundIsOld: true)
        }
        if before.op == "=", after.op.hasSuffix("=") {
            return expansion(of: after, as: before, compoundIsOld: false)
        }
        return nil
    }

    private func expansion(
        of compound: RewriteGrammar.Assignment,
        as plain: RewriteGrammar.Assignment,
        compoundIsOld: Bool
    ) -> Rules? {
        let op = String(compound.op.dropLast())
        // Swift and Go may read the target after the value runs, so an impure value could change what it reads.
        let readsTargetFirst = grammar.language == .javascript || grammar.language == .typescript
        guard RewriteGrammar.compoundOperators.contains(op), grammar.isPlainTarget(compound.target),
              readsTargetFirst || grammar.isPure(compound.value),
              let binary = grammar.binary(grammar.parenthesized(plain.value) ?? plain.value), binary.op == op
        else { return nil }
        if grammar.isScript {
            let compoundLocal = compoundIsOld ? oldLocal : newLocal
            let plainLocal = compoundIsOld ? newLocal : oldLocal
            guard compound.target.kind == "identifier", plain.target.kind == "identifier",
                  compoundLocal(compound.target), plainLocal(plain.target)
            else { return nil }
        }
        func oriented(_ compoundSide: SyntaxNode, _ plainSide: SyntaxNode) -> Rules? {
            compoundIsOld ? compare(compoundSide, plainSide) : compare(plainSide, compoundSide)
        }
        guard let target = oriented(compound.target, plain.target),
              let operand = oriented(compound.target, binary.left),
              let value = oriented(compound.value, binary.right)
              ?? grammar.parenthesized(binary.right).flatMap({ oriented(compound.value, $0) })
              ?? grammar.parenthesized(compound.value).flatMap({ oriented($0, binary.right) })
        else { return nil }
        return target.union(operand).union(value).union(.compoundAssignment)
    }

    /// `a < b` on one side and `b > a` on the other, or `==`/`!=` with its operands swapped.
    private func commutedComparison(_ old: SyntaxNode, _ new: SyntaxNode) -> Rules? {
        guard let before = grammar.binary(old), let after = grammar.binary(new),
              RewriteGrammar.mirroredComparisons[before.op] == after.op,
              allowsComparison(before, isLocal: oldLocal), allowsComparison(after, isLocal: newLocal),
              let left = compare(before.left, after.right), let right = compare(before.right, after.left)
        else { return nil }
        return left.union(right).union(.commutedComparison)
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
        // Python's `None < None` raises an error that names the operator, which the mirror changes.
        if grammar.language == .python, kind == "none", comparison.op != "==", comparison.op != "!=" {
            return false
        }
        return grammar.scalarKind(comparison.right) == kind
    }
}
