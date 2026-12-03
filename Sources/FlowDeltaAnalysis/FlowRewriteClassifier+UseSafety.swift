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
///   key `[k]` can call `toString`; nor be the operand of `typeof` when the value reads a name, since `typeof missing`
///   hides the ReferenceError that reading `missing` into the local throws.
struct LocalUse {
    let roots: [SyntaxNode]
    let path: [SyntaxNode]
    let grammar: RewriteGrammar

    /// The one use of the local `name` in `roots`, or nil when there is none or more than one.
    init?(of name: String, in roots: [SyntaxNode], grammar: RewriteGrammar) {
        var paths: [[SyntaxNode]] = []
        var stack: [SyntaxNode] = []
        for root in roots {
            Self.collectPaths(to: name, from: root, variable: true, grammar: grammar, stack: &stack, into: &paths)
        }
        guard paths.count == 1 else { return nil }
        self.roots = roots
        path = paths[0]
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
        // Swift or Go local may hold a copy, which a store, `&` or method call (by pointer, or `mutating`) changes.
        let copiesValues = grammar.language == .swift || grammar.language == .go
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
        func acts(_ node: SyntaxNode) -> Bool {
            let converts = grammar.isScript && Self.canConvertInScript(node, grammar: grammar)
            if !onPath.contains(node.id), grammar.hasEffect(node) || converts,
               anywhere || node.range.start.utf16Offset < offset
            {
                return true
            }
            return node.children.contains(where: acts)
        }
        return roots.contains(where: acts)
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
        func binds(_ node: SyntaxNode) -> Bool {
            if let name = scan.bindingSites[node.id], names.contains(name) {
                return true
            }
            return node.children.contains(where: binds)
        }
        return roots.contains(where: binds)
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

    /// In JavaScript and TypeScript, whether the use is in the operand of `typeof` while the value reads a name.
    /// `typeof missing` is `"undefined"` for a name nothing declares, where reading it anywhere else throws.
    private func hidesReferenceError(_ value: SyntaxNode) -> Bool {
        guard grammar.isScript, !grammar.variableNames(in: value).isEmpty else { return false }
        return path.contains {
            $0.kind == "unary_expression" && $0.firstChild(fieldName: "operator")?.text == "typeof"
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

    /// Whether a script expression can convert an operand to a primitive, which may call `valueOf` or `toString`:
    /// an arithmetic or comparison operator, or a computed property key, which `ToPropertyKey` converts.
    private static func canConvertInScript(_ node: SyntaxNode, grammar: RewriteGrammar) -> Bool {
        if node.kind == "computed_property_name" {
            return true
        }
        if node.kind == "unary_expression" {
            return ["+", "-", "~"].contains(node.firstChild(fieldName: "operator")?.text ?? "")
        }
        guard node.kind == "binary_expression", let op = grammar.binary(node)?.op else { return false }
        return !["===", "!==", "&&", "||", "??"].contains(op)
    }

    // MARK: Walks

    /// Whether `node` holds a leaf before the use that matches.
    private func hasLeaf(in node: SyntaxNode, where matches: (SyntaxNode) -> Bool) -> Bool {
        guard node.range.start.utf16Offset < offset else { return false }
        if node.children.isEmpty {
            return matches(node)
        }
        return node.children.contains { hasLeaf(in: $0, where: matches) }
    }

    private static func collectPaths(
        to name: String,
        from node: SyntaxNode,
        variable: Bool,
        grammar: RewriteGrammar,
        stack: inout [SyntaxNode],
        into paths: inout [[SyntaxNode]]
    ) {
        stack.append(node)
        defer { stack.removeLast() }
        if node.children.isEmpty {
            if variable, grammar.variableKinds.contains(node.kind), grammar.nameKey(node.text) == name {
                paths.append(stack)
            }
            return
        }
        var previous: SyntaxNode?
        for child in grammar.significantChildren(of: node) {
            let isName = grammar.isNameContext(child, in: node, after: previous)
            collectPaths(
                to: name,
                from: child,
                variable: variable && !isName,
                grammar: grammar,
                stack: &stack,
                into: &paths
            )
            previous = child
        }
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
        "assignment_statement", "short_var_declaration", "for_in_statement", "for_statement", "range_clause"
    ]

    /// Kinds that increment, decrement or delete their operand, as Python's `del t` unbinds `t`.
    static let updateKinds: Set<String> = [
        "update_expression", "inc_statement", "dec_statement", "delete_statement"
    ]

    /// Conditional expressions, whose branches run only on some paths.
    static let conditionalKinds: Set<String> = ["ternary_expression", "conditional_expression"]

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
             ("slice_expression", "operand"?), ("navigation_expression", "target"?):
            return .member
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
        // Swift's `x &= e` and the other compound operators tree-sitter-swift reads as custom infix operators.
        return assignment(parent)?.target.id == node.id
    }

    /// Whether `parent` takes its operand's address or passes it `inout`: Go's `&x`, Swift's `&x`.
    func takesAddress(_ parent: SyntaxNode) -> Bool {
        let children = significantChildren(of: parent)
        return children.count == 2 && children[0].children.isEmpty && !children[0].isNamed && children[0].text == "&"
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
              let callee = significantChildren(of: node).first
        else { return false }
        var name = callee.text.filter { !$0.isWhitespace }
        if callee.kind == "navigation_expression" {
            guard let module = ["Swift.", "XCTest."].first(where: { name.hasPrefix($0) }) else { return false }
            name.removeFirst(module.count)
        } else if !callee.children.isEmpty {
            return false
        }
        return Self.autoclosureFunctions.contains(name) || name.hasPrefix("XCTAssert")
    }

    /// The keys of the variables `node` reads.
    func variableNames(in node: SyntaxNode) -> Set<String> {
        var result: Set<String> = []
        func walk(_ node: SyntaxNode, variable: Bool) {
            if node.children.isEmpty {
                if variable, variableKinds.contains(node.kind) {
                    result.insert(nameKey(node.text))
                }
                return
            }
            var previous: SyntaxNode?
            for child in significantChildren(of: node) {
                walk(child, variable: variable && !isNameContext(child, in: node, after: previous))
                previous = child
            }
        }
        walk(node, variable: true)
        return result
    }
}
