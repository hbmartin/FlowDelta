import FlowDeltaCore
import FlowDeltaParse
import Foundation

/// The syntax the rewrite rules read in one language: which leaves name variables, where a name is something else
/// (a member, a label, a type), which expressions are binary operations and assignments, and which have effects.
struct RewriteGrammar {
    /// A binary operation: `left op right`.
    struct Binary {
        let left: SyntaxNode
        let op: String
        let right: SyntaxNode
    }

    /// An assignment: `target op value`, where `op` is `=` or a compound operator such as `+=`.
    struct Assignment {
        let target: SyntaxNode
        let op: String
        let value: SyntaxNode
    }

    let language: SourceLanguage
    let rules: LanguageNoiseRules
    /// Leaf kinds that can name a variable.
    let variableKinds: Set<String>
    /// Kinds whose syntax names something other than a variable, such as a type.
    let nameKinds: Set<String>
    /// Fields that hold a label rather than a variable, as `parent.field`, such as a keyword argument's name.
    let nameFields: Set<String>
    /// Kinds that assign with `=` or a compound operator. Empty where `x op= e` is not `x = x op e`.
    let assignmentKinds: Set<String>
    /// Kinds that begin a lexical scope for the names declared directly inside them.
    let scopeKinds: Set<String>

    var isScript: Bool {
        language == .javascript || language == .typescript
    }

    static let opaqueRustMacroKinds: Set<String> = ["token_tree", "token_tree_pattern", "macro_definition"]

    init(language: SourceLanguage) {
        self.language = language
        rules = LanguageProfile.profile(for: language).noise
        switch language {
        case .swift:
            variableKinds = ["simple_identifier"]
            nameKinds = [
                "value_argument_label", "navigation_suffix", "key_path_expression", "key_path_string_expression",
                "user_type", "type_annotation", "type_identifier", "type_arguments"
            ]
            nameFields = ["tuple_expression.name", "lambda_parameter.external_name"]
            assignmentKinds = ["assignment"]
            scopeKinds = [
                "statements", "for_statement", "while_statement", "repeat_while_statement", "if_statement",
                "catch_block", "switch_entry", "lambda_literal"
            ]
        case .javascript, .typescript:
            variableKinds = ["identifier"]
            nameKinds = ["type_annotation", "type_identifier", "type_arguments", "statement_identifier"]
            nameFields = []
            assignmentKinds = ["assignment_expression", "augmented_assignment_expression"]
            scopeKinds = [
                "statement_block", "for_statement", "for_in_statement", "catch_clause", "switch_body",
                "arrow_function", "function_expression", "class_body"
            ]
        case .go:
            variableKinds = ["identifier"]
            nameKinds = ["type_identifier", "qualified_type", "label_name", "field_identifier", "type_arguments"]
            // A composite literal's bare key is a field name or reads a variable; see `isLiteralKey`.
            nameFields = []
            assignmentKinds = ["assignment_statement"]
            scopeKinds = [
                "block", "for_statement", "if_statement", "expression_switch_statement", "type_switch_statement",
                "select_statement", "expression_case", "type_case", "communication_case", "default_case",
                "func_literal"
            ]
        case .rust:
            variableKinds = ["identifier", "self"]
            // A path's segments name modules, types and items, never variables.
            nameKinds = [
                "type_identifier", "scoped_type_identifier", "scoped_identifier", "field_identifier", "type_arguments",
                "label", "lifetime", "primitive_type"
            ]
            nameFields = ["macro_invocation.macro"]
            // `x += e` calls `AddAssign`, which a type can implement apart from `Add`.
            assignmentKinds = ["assignment_expression"]
            scopeKinds = [
                "block", "for_expression", "while_expression", "loop_expression", "if_expression", "match_arm",
                "closure_expression"
            ]
        case .python:
            variableKinds = ["identifier"]
            nameKinds = ["type"]
            nameFields = ["keyword_argument.name", "attribute.attribute"]
            // `x += e` calls `__iadd__`, which mutates a list in place where `x = x + e` makes a new one.
            assignmentKinds = []
            scopeKinds = []
        }
    }

    /// The identifier `text` as a key that compares as the language compares identifiers.
    func nameKey(_ text: String) -> String {
        Self.nameKey(text, language: language)
    }

    /// The identifier `text` as a key that compares as `language` compares identifiers: trimmed, without Swift's
    /// backticks, in NFKC for Python (which reads identifiers so, making `ﬁle` and `file` one name), and then by
    /// Unicode scalars, with each non-ASCII scalar spelled `\u{hex}`. Swift's `String` equality is canonical
    /// equivalence, under which `é` and `e` followed by U+0301 are one name, though most languages read them as two.
    static func nameKey(_ text: String, language: SourceLanguage?) -> String {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if language == .swift, name.count > 2, name.hasPrefix("`"), name.hasSuffix("`") {
            name = String(name.dropFirst().dropLast())
        }
        // Rust's raw identifier `r#match` names `match`.
        if language == .rust, name.count > 2, name.hasPrefix("r#") {
            name = String(name.dropFirst(2))
        }
        guard !name.utf8.allSatisfy({ $0 < 0x80 }) else { return name }
        if language == .python {
            name = name.precomposedStringWithCompatibilityMapping
        }
        var result = ""
        for scalar in name.unicodeScalars {
            if scalar.isASCII {
                result.unicodeScalars.append(scalar)
            } else {
                result += "\\u{\(String(scalar.value, radix: 16))}"
            }
        }
        return result
    }

    /// Compound operators `x op= e` that mean `x = x op e`.
    static let compoundOperators: Set<String> = ["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>"]

    /// Each comparison and the one it becomes with its operands swapped.
    static let mirroredComparisons: [String: String] = [
        "<": ">", ">": "<", "<=": ">=", ">=": "<=", "==": "==", "!=": "!=", "===": "===", "!==": "!=="
    ]

    /// Kinds that call, assign, await, yield, construct, subscript or otherwise do more than read.
    static let effectKinds: Set<String> = [
        "call_expression", "call", "new_expression", "await_expression", "await", "yield_expression", "yield",
        "assignment", "assignment_expression", "augmented_assignment", "augmented_assignment_expression",
        "assignment_statement", "update_expression", "inc_statement", "dec_statement", "subscript_expression",
        "subscript", "index_expression", "slice_expression", "type_assertion_expression", "named_expression",
        "try_expression", "send_statement", "macro_invocation", "compound_assignment_expr", "return_expression",
        "break_expression", "continue_expression"
    ]

    /// Tokens that do more than read, wherever they appear.
    static let effectTokens: Set<String> = [
        "++", "--", "await", "yield", "new", "delete", "<-", "try", "try?", "try!", "throw"
    ]

    /// Kinds whose body runs later or more than once, so an expression moved into them is evaluated differently.
    static let deferredKinds: Set<String> = [
        "lambda_literal", "arrow_function", "function_expression", "func_literal", "lambda", "function_declaration",
        "generator_function", "list_comprehension", "set_comprehension", "dictionary_comprehension",
        "generator_expression", "class_declaration", "closure_expression", "async_block", "function_item",
        // A Rust loop in value position, as in `let x = loop { … }`, runs its body any number of times.
        "loop_expression", "while_expression", "for_expression"
    ]

    /// Operators whose right operand runs only on some paths.
    static let shortCircuitOperators: Set<String> = ["&&", "||", "??", "and", "or"]

    // MARK: Shapes

    /// The children that are not comments.
    func significantChildren(of node: SyntaxNode) -> [SyntaxNode] {
        node.children.filter { !rules.commentKinds.contains($0.kind) }
    }

    /// The expression inside redundant parentheses, such as `(e)`, or nil for anything else.
    func parenthesized(_ node: SyntaxNode) -> SyntaxNode? {
        let children = significantChildren(of: node)
        guard node.kind == "parenthesized_expression" || node.kind == "tuple_expression", children.count == 3,
              children[0].text == "(", children[2].text == ")", children[1].fieldName != "name"
        else { return nil }
        return children[1]
    }

    func strippingParentheses(_ expression: SyntaxNode) -> SyntaxNode {
        var node = expression
        while let inner = parenthesized(node) {
            node = inner
        }
        return node
    }

    func binary(_ node: SyntaxNode) -> Binary? {
        let children = significantChildren(of: node)
        guard children.count == 3, children[1].children.isEmpty,
              ["op", "operator", "operators"].contains(children[1].fieldName ?? "")
        else { return nil }
        return Binary(left: children[0], op: children[1].text, right: children[2])
    }

    func assignment(_ node: SyntaxNode) -> Assignment? {
        // tree-sitter-swift reads `x &= e`, `x |= e`, `x ^= e`, `x <<= e` and `x >>= e` as custom infix operators.
        if language == .swift, node.kind == "infix_expression", let infix = binary(node), infix.op.hasSuffix("="),
           Self.compoundOperators.contains(String(infix.op.dropLast()))
        {
            return Assignment(target: infix.left, op: infix.op, value: infix.right)
        }
        let children = significantChildren(of: node)
        guard assignmentKinds.contains(node.kind), children.count == 3, children[1].children.isEmpty,
              let target = unwrapped(children[0]), let value = unwrapped(children[2])
        else { return nil }
        return Assignment(target: target, op: children[1].text, value: value)
    }

    /// A Swift assignment's target wrapper or a Go one-element expression list, unwrapped.
    private func unwrapped(_ node: SyntaxNode) -> SyntaxNode? {
        guard node.kind == "directly_assignable_expression" || node.kind == "expression_list" else { return node }
        let children = significantChildren(of: node)
        return children.count == 1 ? children[0] : nil
    }

    /// Whether `node` is a variable or a member chain on one, with no call or subscript: `x`, `self.x`, `a.b.c`.
    func isPlainTarget(_ expression: SyntaxNode) -> Bool {
        var node = expression
        while !node.children.isEmpty {
            switch node.kind {
            case "self_expression":
                return true
            case "navigation_expression":
                guard let target = node.firstChild(fieldName: "target"),
                      let suffix = node.firstChild(fieldName: "suffix"), suffix.kind == "navigation_suffix"
                else { return false }
                let parts = significantChildren(of: suffix)
                guard parts.count == 2, parts[0].text == ".", parts[1].children.isEmpty else { return false }
                node = target
            case "member_expression", "selector_expression", "field_expression":
                let children = significantChildren(of: node)
                guard children.count == 3, children[1].text == ".", children[2].children.isEmpty else { return false }
                node = children[0]
            default:
                return false
            }
        }
        return variableKinds.contains(node.kind) || node.kind == "this"
    }

    /// Whether evaluating `node` only reads: no call, assignment, `await`, `try`, `++`/`--`, `new`, `yield` or
    /// subscript.
    func isPure(_ node: SyntaxNode) -> Bool {
        !node.containsDescendant(where: hasEffect)
    }

    /// Whether `node` itself, apart from its children, does more than read.
    func hasEffect(_ node: SyntaxNode) -> Bool {
        if isScript {
            // A plain property access may invoke a getter or proxy trap.
            if node.kind == "member_expression" {
                return true
            }
            // Converting a nonliteral computed key can call the key's toString or valueOf.
            if node.kind == "computed_property_name" {
                return significantChildren(of: node).first(where: \.isNamed).flatMap(scalarKind) == nil
            }
        }
        if Self.effectKinds.contains(node.kind) {
            return true
        }
        return node.children.isEmpty && !node.isNamed && Self.effectTokens.contains(node.text)
    }

    /// Literal expressions whose comparison cannot call user code in JavaScript or Python.
    func scalarKind(_ expression: SyntaxNode) -> String? {
        let node = strippingParentheses(expression)
        if node.kind == "string", let first = node.text.first, first == "'" || first == "\"" {
            return node.kind
        }
        switch node.kind {
        case "true", "false": return "bool"
        case "number" where isScript: return node.text.hasSuffix("n") ? "bigint" : "number"
        case "integer", "float":
            return language == .python && (node.text.hasSuffix("j") || node.text.hasSuffix("J"))
                ? "imaginary" : node.kind
        case "none", "null": return node.kind
        default: return nil
        }
    }

    /// Whether `child` of `parent` names something other than a variable: a member after a dot, a label, a type.
    /// A Go composite literal's bare key is not one: it may read a variable; see `isLiteralKey`.
    func isNameContext(_ child: SyntaxNode, in parent: SyntaxNode, after previous: SyntaxNode?) -> Bool {
        if nameKinds.contains(child.kind) || child.kind.hasSuffix("_type") || isLabel(child, in: parent) {
            return true
        }
        return isMember(after: previous)
    }

    /// Whether `child` is a Go composite literal's bare identifier key. In a map literal it reads a variable; in a
    /// struct literal it names a field. The syntax does not say which, as `S{t: 1}` may build either, so a key is
    /// read both ways, which only rules out more: it counts as a use of its name wherever uses are counted, and it
    /// compares as written, so no rename or substitution applies there. It stays a mentioned name, so no local is
    /// renamed to it.
    func isLiteralKey(_ child: SyntaxNode, in parent: SyntaxNode) -> Bool {
        guard language == .go, parent.kind == "keyed_element" else { return false }
        let named = significantChildren(of: parent).filter(\.isNamed)
        guard child.fieldName == "key" || (named.count > 1 && named[0].id == child.id) else { return false }
        let inner = significantChildren(of: child)
        let key = child.kind == "literal_element" && inner.count == 1 ? inner[0] : child
        return key.children.isEmpty && variableKinds.contains(key.kind)
    }

    /// Whether `child` of `parent` is an argument, keyword or tuple label, which no binding can shadow.
    func isLabel(_ child: SyntaxNode, in parent: SyntaxNode) -> Bool {
        if child.kind == "value_argument_label" {
            return true
        }
        guard let field = child.fieldName else { return false }
        return nameFields.contains("\(parent.kind).\(field)")
    }

    /// Whether a leaf after `previous` is a member name, as after a dot.
    func isMember(after previous: SyntaxNode?) -> Bool {
        guard let previous, !previous.isNamed else { return false }
        return previous.text == "." || previous.text == "?."
    }
}
