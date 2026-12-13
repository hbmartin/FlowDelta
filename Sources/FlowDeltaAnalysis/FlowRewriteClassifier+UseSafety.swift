import FlowDeltaCore
import Foundation

/// The one place a statement uses a local: the path from one of the statement's syntax roots down to the use.
///
/// Moving the local's value into this place, or out of it, keeps behavior only when the value runs at the same moment
/// and means the same there. The use must
/// - only read the local: not assign, update, delete, take the address of or pass `inout` the local, and, in Swift
///   and Go, where a local holds a copy of a value, not store into or call a member of it;
/// - not be deferred or conditional: not in a closure or comprehension, the right of `&&`, `||` or `??`, a branch of
///   a conditional expression, a later Swift condition, an optional chain, or the argument of an `assert`,
///   `precondition` or other standard Swift function that takes an autoclosure;
/// - run after nothing that acts: nothing before it in the statement may call, assign or otherwise act, and nothing
///   anywhere in it in Go, which leaves operand order open, or in a Python or Swift assignment whose target holds
///   the use, because the assigned value runs first;
/// - not sit under a new binding of a name the value reads, such as `if let x = …` for a value that reads `x`;
/// - in JavaScript and TypeScript, not be a callee or a template's tag, where the value could change the call's
///   `this` (`h(e)` has none, `o.h(e)` has `o`) or make an indirect `eval` direct, nor an argument or index of an
///   optional chain; and nothing before it may convert a value, as `+x` or `a < b` can call `valueOf`, or a computed
///   key `[k]` can call `toString`; nor substitute a bare name as the operand of `typeof`, since `typeof missing`
///   hides the ReferenceError that reading `missing` into the local throws.
struct LocalUse {
    let roots: [SyntaxNode]
    let path: [SyntaxNode]
    let grammar: RewriteGrammar

    /// The one use of the local `name` in `roots`, or nil when there is none or more than one.
    init?(of name: String, in roots: [SyntaxNode], grammar: RewriteGrammar) {
        guard let path = Self.uniquePath(to: name, in: roots, grammar: grammar) else { return nil }
        self.roots = roots
        self.path = path
        self.grammar = grammar
    }

    /// Whether replacing this use with the local's value, or the value with a use, keeps behavior.
    func keepsBehavior(inlining local: FlowRewriteClassifier.LocalDeclaration, scan: RewriteBodyScan) -> Bool {
        isReadOnly && !isConditional && !actsFirst && !rebindsNames(in: local.value, scan: scan)
            && !changesScriptEvaluation && !hidesReferenceError(local.value)
    }

    private var offset: Int {
        path.last?.range.start.utf16Offset ?? 0
    }

    // MARK: Conditions

    /// Whether the use only reads the local.
    private var isReadOnly: Bool {
        var index = path.count - 1
        var throughMember = false
        while index > 0, let step = grammar.chainStep(from: path[index], to: path[index - 1]) {
            throughMember = throughMember || step == .member
            index -= 1
        }
        guard index > 0 else { return true }
        let place = path[index]
        let parent = path[index - 1]
        let writes = grammar.isWriteTarget(place, of: parent) || RewriteGrammar.updateKinds.contains(parent.kind)
            || grammar.takesAddress(parent)
        guard throughMember else { return !writes }
        // A script or Python local holds a reference, so writing a member of it writes the member of the value. A
        // Swift, Go or Rust local may hold a copy, which a store, `&` or method call (by pointer, `mutating` or
        // `&mut self`) changes.
        let copiesValues = grammar.language == .swift || grammar.language == .go || grammar.language == .rust
        return !(copiesValues && (writes || grammar.isCallee(place, of: parent)))
    }

    /// Whether the use runs later, more than once, or only on some paths through the statement.
    private var isConditional: Bool {
        for (ancestor, child) in zip(path, path.dropFirst()) {
            if RewriteGrammar.deferredKinds.contains(ancestor.kind) {
                return true
            }
            if let binary = grammar.binary(ancestor), RewriteGrammar.shortCircuitOperators.contains(binary.op),
               binary.right.id == child.id
            {
                return true
            }
            if RewriteGrammar.conditionalKinds.contains(ancestor.kind), child.fieldName != "condition" {
                return true
            }
            if ancestor.kind == "let_chain",
               grammar.significantChildren(of: ancestor).first(where: \.isNamed)?.id != child.id
            {
                return true
            }
            if ancestor.kind == "nil_coalescing_expression", child.fieldName == "if_nil" {
                return true
            }
            if grammar.isAutoclosureCall(ancestor), child.kind == "call_suffix" {
                return true
            }
        }
        // A later Swift condition runs only when the earlier ones hold.
        if grammar.language == .swift,
           roots.contains(where: { $0.children.isEmpty && $0.text == "," && $0.range.start.utf16Offset < offset })
        {
            return true
        }
        // An optional chain skips the rest of its expression when its base is nil.
        // A `?` of a conditional expression before the use also counts, which only rules out more.
        return roots.contains { root in
            hasLeaf(in: root) { $0.kind == "optional_chain" || !$0.isNamed && ($0.text == "?." || $0.text == "?") }
        }
    }

    /// Whether anything that acts runs before the use, or anywhere in the statement where order is open.
    private var actsFirst: Bool {
        let onPath = Set(path.map(\.id))
        let anywhere = grammar.language == .go || (!grammar.isScript && isInAssignmentTarget)
        return roots.contains { root in
            root.containsDescendant { node in
                let converts = grammar.isScript && Self.canConvertInScript(node, grammar: grammar)
                return !onPath.contains(node.id) && (grammar.hasEffect(node) || converts)
                    && (anywhere || node.range.start.utf16Offset < offset)
            }
        }
    }

    private var isInAssignmentTarget: Bool {
        zip(path, path.dropFirst()).contains { ancestor, child in
            RewriteGrammar.writeKinds.contains(ancestor.kind)
                && (child.fieldName == "left" || child.fieldName == "target")
        }
    }

    /// Whether the statement binds a name the value reads, so the value would read another variable there.
    private func rebindsNames(in value: SyntaxNode, scan: RewriteBodyScan) -> Bool {
        let names = grammar.variableNames(in: value)
        guard !names.isEmpty else { return false }
        return roots.contains { root in
            root.containsDescendant { node in
                scan.bindingSites[node.id].map(names.contains) ?? false
            }
        }
    }

    /// In JavaScript and TypeScript, whether moving the value changes how the expression around the use evaluates:
    /// a callee or a template's tag may lose or gain its `this`, or turn an indirect `eval` into a direct one, and
    /// the arguments or index of an optional chain run only when its base is not nullish.
    private var changesScriptEvaluation: Bool {
        guard grammar.isScript else { return false }
        return zip(path, path.dropFirst()).contains { parent, child in
            switch (parent.kind, child.fieldName) {
            case ("call_expression", "function"?):
                true
            case ("call_expression", "arguments"?), ("subscript_expression", "index"?):
                Self.hasOptionalChain(parent)
            default:
                false
            }
        }
    }

    /// Whether the substitution puts a bare name directly under a script `typeof` operator.
    /// `typeof missing` is `"undefined"` for a name nothing declares, where reading it anywhere else throws.
    private func hidesReferenceError(_ value: SyntaxNode) -> Bool {
        guard grammar.isScript, grammar.strippingParentheses(value).kind == "identifier" else { return false }
        var index = path.count - 1
        while index > 0, grammar.parenthesized(path[index - 1])?.id == path[index].id {
            index -= 1
        }
        guard index > 0 else { return false }
        let parent = path[index - 1]
        return parent.kind == "unary_expression" && parent.firstChild(fieldName: "operator")?.text == "typeof"
    }

    private static func hasOptionalChain(_ node: SyntaxNode) -> Bool {
        var pending = [node]
        while let current = pending.popLast() {
            for child in current.children {
                if child.kind == "optional_chain" || child.kind == "?." {
                    return true
                }
                if child.fieldName == "function" || child.fieldName == "object" {
                    pending.append(child)
                }
            }
        }
        return false
    }

    /// Whether a script expression can convert an operand to a primitive, which may call `valueOf` or `toString`:
    /// an arithmetic or comparison operator, or a computed property key, which `ToPropertyKey` converts.
    private static func canConvertInScript(_ node: SyntaxNode, grammar: RewriteGrammar) -> Bool {
        if node.kind == "unary_expression" {
            return ["+", "-", "~"].contains(node.firstChild(fieldName: "operator")?.text ?? "")
        }
        guard node.kind == "binary_expression", let op = grammar.binary(node)?.op else { return false }
        return !["===", "!==", "&&", "||", "??"].contains(op)
    }

    // MARK: Walks

    /// Whether `node` holds a leaf before the use that matches.
    private func hasLeaf(in node: SyntaxNode, where matches: (SyntaxNode) -> Bool) -> Bool {
        var pending = [node]
        while let current = pending.popLast() {
            guard current.range.start.utf16Offset < offset else { continue }
            if current.children.isEmpty, matches(current) {
                return true
            }
            pending.append(contentsOf: current.children.reversed())
        }
        return false
    }

    private static func uniquePath(to name: String, in roots: [SyntaxNode], grammar: RewriteGrammar) -> [SyntaxNode]? {
        struct Step {
            let node: SyntaxNode
            let variable: Bool
            let parent: Int?
        }
        var pending = roots.reversed().map { Step(node: $0, variable: true, parent: nil) }
        var ancestors: [Step] = []
        var result: [SyntaxNode]?
        while let step = pending.popLast() {
            let node = step.node
            if node.children.isEmpty {
                guard step.variable, grammar.variableKinds.contains(node.kind),
                      grammar.nameKey(node.text) == name
                else {
                    continue
                }
                guard result == nil else { return nil }
                var path = [node]
                var parent = step.parent
                while let index = parent {
                    path.append(ancestors[index].node)
                    parent = ancestors[index].parent
                }
                result = Array(path.reversed())
                continue
            }
            let parent = ancestors.count
            ancestors.append(step)
            pending.append(contentsOf: grammar.variableChildren(of: node, variable: step.variable).reversed().map {
                Step(node: $0.node, variable: $0.variable, parent: parent)
            })
        }
        return result
    }
}

extension RewriteGrammar {
    /// How a node continues into its parent as part of one place.
    enum ChainStep {
        /// The node is the object of a member access or a subscript.
        case member
        /// The parent only wraps the node: parentheses, a Swift assignment target, a Go expression list.
        case wrapper
    }

    /// Kinds that write their `left` or `target`.
    static let writeKinds: Set<String> = [
        "assignment", "assignment_expression", "augmented_assignment_expression", "augmented_assignment",
        "assignment_statement", "short_var_declaration", "for_in_statement", "for_statement", "range_clause",
        "compound_assignment_expr"
    ]

    /// Rust kinds that bind their `pattern`, which writes the names in it.
    static let patternWriteKinds: Set<String> = ["let_declaration", "let_condition", "for_expression"]

    /// Kinds that increment, decrement or delete their operand, as Python's `del t` unbinds `t`.
    static let updateKinds: Set<String> = [
        "update_expression", "inc_statement", "dec_statement", "delete_statement"
    ]

    /// Conditional expressions, whose branches run only on some paths: everything but their `condition`. A Rust
    /// `match_arm` is all branch, its guard included.
    static let conditionalKinds: Set<String> = [
        "ternary_expression", "conditional_expression", "if_expression", "match_arm"
    ]

    /// Standard Swift functions whose arguments are autoclosures that may never run.
    static let autoclosureFunctions: Set<String> = [
        "assert", "assertionFailure", "precondition", "preconditionFailure", "fatalError"
    ]

    /// How `child` continues into `parent` as the base of one place, or nil when `parent` uses it otherwise.
    func chainStep(from child: SyntaxNode, to parent: SyntaxNode) -> ChainStep? {
        if parenthesized(parent)?.id == child.id || parent.kind == "directly_assignable_expression"
            || parent.kind == "expression_list"
        {
            return .wrapper
        }
        switch (parent.kind, child.fieldName) {
        case ("member_expression", "object"?), ("subscript_expression", "object"?), ("attribute", "object"?),
             ("subscript", "value"?), ("selector_expression", "operand"?), ("index_expression", "operand"?),
             ("slice_expression", "operand"?), ("navigation_expression", "target"?), ("field_expression", "value"?):
            return .member
        case ("index_expression", nil) where language == .rust:
            // tree-sitter-rust gives an index expression's operand and index no fields.
            return significantChildren(of: parent).first?.id == child.id ? .member : nil
        case ("call_expression", _) where language == .swift:
            // A Swift subscript is a call with brackets.
            let arguments = parent.children.first { $0.kind == "call_suffix" }?.firstDescendant(kind: "value_arguments")
            let isSubscript = arguments?.children.first?.text == "["
            return isSubscript && significantChildren(of: parent).first?.id == child.id ? .member : nil
        default:
            return nil
        }
    }

    /// Whether `parent` writes `node`: as an assignment's target, or a loop's or declaration's left side.
    func isWriteTarget(_ node: SyntaxNode, of parent: SyntaxNode) -> Bool {
        if Self.writeKinds.contains(parent.kind), node.fieldName == "left" || node.fieldName == "target" {
            return true
        }
        if Self.patternWriteKinds.contains(parent.kind), node.fieldName == "pattern" {
            return true
        }
        // Swift's `x &= e` and the other compound operators tree-sitter-swift reads as custom infix operators.
        return assignment(parent)?.target.id == node.id
    }

    /// Whether `parent` takes its operand's address or passes it `inout`: Go's `&x`, Swift's `&x`, Rust's `&x` and
    /// `&mut x`.
    func takesAddress(_ parent: SyntaxNode) -> Bool {
        if language == .rust, parent.kind == "reference_expression" {
            return true
        }
        let children = significantChildren(of: parent)
        let isMutableBorrow = parent.kind == "reference_expression" && children.count == 3
            && children[1].kind == "mutable_specifier"
        return isMutableBorrow
            || children.count == 2 && children[0].children.isEmpty && !children[0].isNamed && children[0].text == "&"
    }

    /// Whether `node` is the function `parent` calls.
    func isCallee(_ node: SyntaxNode, of parent: SyntaxNode) -> Bool {
        parent.kind == "call_expression"
            && (node.fieldName == "function" || significantChildren(of: parent).first?.id == node.id)
    }

    /// Whether `node` calls a standard Swift function whose arguments are autoclosures, such as `assert`, by its name
    /// alone or qualified by its module, as `Swift.assert` or `XCTest.XCTAssertEqual`.
    func isAutoclosureCall(_ node: SyntaxNode) -> Bool {
        guard language == .swift, node.kind == "call_expression",
              let expression = significantChildren(of: node).first
        else { return false }
        let callee = strippingParentheses(expression)
        let name: String
        if callee.kind == "navigation_expression" {
            guard let target = callee.firstChild(fieldName: "target"),
                  let suffix = callee.firstChild(fieldName: "suffix")
            else { return false }
            let module = strippingParentheses(target)
            guard module.kind == "simple_identifier", ["Swift", "XCTest"].contains(nameKey(module.text)) else {
                return false
            }
            let parts = significantChildren(of: suffix)
            guard parts.count == 2, parts[0].kind == ".", parts[1].kind == "simple_identifier" else { return false }
            name = nameKey(parts[1].text)
        } else {
            guard callee.kind == "simple_identifier" else { return false }
            name = nameKey(callee.text)
        }
        return Self.autoclosureFunctions.contains(name) || name.hasPrefix("XCTAssert")
    }

    /// The keys of the variables `node` reads.
    func variableNames(in node: SyntaxNode) -> Set<String> {
        var result: Set<String> = []
        var pending = [(node: node, variable: true)]
        while let (node, variable) = pending.popLast() {
            if node.children.isEmpty {
                if variable, variableKinds.contains(node.kind) {
                    result.insert(nameKey(node.text))
                }
            } else {
                pending.append(contentsOf: variableChildren(of: node, variable: variable).reversed())
            }
        }
        return result
    }

    fileprivate func variableChildren(of node: SyntaxNode, variable: Bool) -> [(node: SyntaxNode, variable: Bool)] {
        var previous: SyntaxNode?
        return significantChildren(of: node).map { child in
            defer { previous = child }
            return (node: child, variable: variable && !isNameContext(child, in: node, after: previous))
        }
    }
}
