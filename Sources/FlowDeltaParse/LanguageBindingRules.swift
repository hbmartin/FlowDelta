import FlowDeltaCore

/// Which syntax binds names in a language, for def-use read from syntax trees instead of text.
public struct LanguageBindingRules: Hashable, Sendable {
    /// Leaf kinds that name a variable.
    public let identifierKinds: Set<String>
    /// Names that never hold a value, such as Go's blank identifier.
    public let ignoredNames: Set<String>
    /// Statement or clause kinds whose named field holds assignment targets, such as `assignment` → `left`.
    public let targetFields: [String: String]
    /// Kinds that read their target before writing it, such as `x += 1` and `i++`.
    public let compoundKinds: Set<String>
    /// Kinds whose `operator` child decides compoundness: anything but `=` and `:=` reads the target.
    public let operatorAssignmentKinds: Set<String>
    /// Declaration kinds whose `name` fields are bound, such as Go's `var_spec`.
    public let declarationKinds: Set<String>
    /// Kinds whose identifiers are all bound, such as Python's `as_pattern_target`.
    public let aliasKinds: Set<String>
    /// Kinds that group targets, so their identifiers are bound too.
    public let targetGroupKinds: Set<String>
    /// Statements naming variables that are not local, such as `global x`.
    public let nonLocalKinds: Set<String>
    /// Expressions with their own scope: names they bind stay inside, the names they read are uses.
    public let scopedKinds: Set<String>
    /// The fields of a scoped expression that bind its names, such as a lambda's `parameters`.
    public let scopedBindingFields: Set<String>
    /// Nested declarations that bind their `name`. Their bodies are skipped, because they run later.
    public let nestedDeclarationKinds: Set<String>
    /// Kinds inside a nested declaration that run when it is declared, such as Python's decorators.
    public let definitionTimeKinds: Set<String>
    /// Fields inside a nested declaration that run when it is declared, such as a parameter's default `value` and
    /// a class's `superclasses`.
    public let definitionTimeFields: Set<String>
    /// Member accesses whose named field is a member name, not a variable, such as `attribute` → `attribute`.
    public let memberFields: [String: String]
    /// Kinds whose leading key is a name, not a variable, such as `f(key=value)` and `T{Field: value}`.
    public let keyedKinds: Set<String>
    /// Fields that hold types, which are never data.
    public let typeFields: Set<String>
    /// Assignment kinds that write their target only when this field holds a value, such as Python's `x: int`.
    public let valueFields: [String: String]
    /// Comprehension clauses that bind loop targets. The first clause's `right` runs in the enclosing scope, and an
    /// assignment expression anywhere in the comprehension binds there too.
    public let comprehensionClauseKinds: Set<String>
    /// Literal kinds whose keys are evaluated when their `type` field has one of these kinds, such as a Go map's
    /// keys and an array's or slice's index keys.
    public let evaluatedKeyLiterals: [String: Set<String>]
    /// Return statements that read the callable's named results when they return no expression.
    public let bareReturnKinds: Set<String>
    /// Assignment operators that declare their targets in the innermost scope, such as Go's `:=`.
    public let declaringOperators: Set<String>
    /// Kinds that end the names declared inside them, such as Go blocks, case clauses, and the `if`, `for` and
    /// `switch` statements whose headers declare names. Empty when names live for the whole function, as in Python.
    public let blockScopeKinds: Set<String>
    /// Kinds whose `targetFields` target always declares new names in the innermost scope, such as Rust's `let`.
    public var declaringKinds: Set<String> = []
    /// Kinds that name no variable and read none, such as Rust's paths (`crate::f`), labels and attributes.
    public var opaqueKinds: Set<String> = []
    /// Whether a capitalized bare name in a pattern is a constant or a variant it compares, such as Rust's `None`,
    /// rather than a name it binds.
    public var capitalizedPatternNamesAreConstants = false
    /// Kinds that hold a macro's raw tokens, such as Rust's `token_tree`. A name in one reads a variable unless a
    /// path, a member access, a macro call or a named argument makes it a name of something else.
    public var tokenTreeKinds: Set<String> = []
    /// Macros whose first string literal names the variables it formats, such as Rust's `println!("{total}")`.
    public var formatMacros: Set<String> = []

    /// The names one parameter declares: a bare identifier, its `name` fields, the names its `pattern` binds, or else
    /// the first identifier outside its type and default, as in `*args`, `**kwargs` and `name: type`.
    public func declaredNames(ofParameter parameter: SyntaxNode) -> [String] {
        if identifierKinds.contains(parameter.kind) {
            return [parameter.text]
        }
        if capitalizedPatternNamesAreConstants, let pattern = parameter.firstChild(fieldName: "pattern") {
            return patternNames(pattern)
        }
        let named = parameter.children.filter { $0.fieldName == "name" && identifierKinds.contains($0.kind) }
        if !named.isEmpty {
            return named.map(\.text)
        }
        func first(_ node: SyntaxNode) -> String? {
            for child in node.children where child.fieldName != "type" && child.fieldName != "value" {
                if identifierKinds.contains(child.kind) {
                    return child.text
                }
                if let found = first(child) {
                    return found
                }
            }
            return nil
        }
        return first(parameter).map { [$0] } ?? []
    }

    /// The names a destructuring pattern binds, in source order: its identifiers outside types, paths and field
    /// names, without the capitalized constants and variants it compares.
    public func patternNames(_ pattern: SyntaxNode) -> [String] {
        if identifierKinds.contains(pattern.kind) {
            let isConstant = capitalizedPatternNamesAreConstants && pattern.text.first?.isUppercase == true
            return isConstant || ignoredNames.contains(pattern.text) ? [] : [pattern.text]
        }
        guard !opaqueKinds.contains(pattern.kind) else { return [] }
        return pattern.children
            .filter { $0.isNamed && !typeFields.contains($0.fieldName ?? "") && $0.fieldName != "name" }
            .flatMap(patternNames)
    }
}

public extension LanguageProfile {
    /// How the language binds names, or nil when data flow reads its text instead.
    var binding: LanguageBindingRules? {
        switch language {
        case .swift, .typescript, .javascript:
            nil
        case .python:
            LanguageBindingRules(
                identifierKinds: ["identifier"],
                ignoredNames: [],
                targetFields: [
                    "assignment": "left", "augmented_assignment": "left", "for_statement": "left",
                    "for_in_clause": "left", "named_expression": "name"
                ],
                compoundKinds: ["augmented_assignment"],
                operatorAssignmentKinds: [],
                declarationKinds: [],
                aliasKinds: ["as_pattern_target"],
                targetGroupKinds: [
                    "pattern_list", "tuple_pattern", "list_pattern", "list_splat_pattern", "parenthesized_expression",
                    "expression_list", "tuple", "list"
                ],
                nonLocalKinds: ["global_statement", "nonlocal_statement"],
                scopedKinds: [
                    "lambda", "list_comprehension", "set_comprehension", "dictionary_comprehension",
                    "generator_expression"
                ],
                scopedBindingFields: ["parameters"],
                nestedDeclarationKinds: ["function_definition", "class_definition", "decorated_definition"],
                definitionTimeKinds: ["decorator"],
                definitionTimeFields: ["value", "superclasses"],
                memberFields: ["attribute": "attribute"],
                keyedKinds: ["keyword_argument"],
                typeFields: ["type", "return_type"],
                valueFields: ["assignment": "right"],
                comprehensionClauseKinds: ["for_in_clause"],
                evaluatedKeyLiterals: [:],
                bareReturnKinds: [],
                declaringOperators: [],
                blockScopeKinds: []
            )
        case .go:
            LanguageBindingRules(
                identifierKinds: ["identifier"],
                ignoredNames: ["_"],
                targetFields: [
                    "short_var_declaration": "left", "assignment_statement": "left", "range_clause": "left",
                    "inc_statement": "", "dec_statement": "", "receive_statement": "left"
                ],
                compoundKinds: ["inc_statement", "dec_statement"],
                operatorAssignmentKinds: ["assignment_statement"],
                declarationKinds: ["var_spec", "const_spec"],
                aliasKinds: [],
                targetGroupKinds: ["expression_list"],
                nonLocalKinds: [],
                scopedKinds: ["func_literal"],
                scopedBindingFields: ["parameters", "result"],
                nestedDeclarationKinds: [],
                definitionTimeKinds: [],
                definitionTimeFields: [],
                memberFields: [:],
                keyedKinds: ["keyed_element"],
                typeFields: ["type"],
                valueFields: [:],
                comprehensionClauseKinds: [],
                evaluatedKeyLiterals: [
                    "composite_literal": ["map_type", "slice_type", "array_type", "implicit_length_array_type"]
                ],
                bareReturnKinds: ["return_statement"],
                declaringOperators: [":="],
                blockScopeKinds: [
                    "block", "if_statement", "for_statement", "expression_switch_statement", "type_switch_statement",
                    "select_statement", "expression_case", "default_case", "type_case", "communication_case"
                ]
            )
        case .rust:
            Self.rustBindingRules
        }
    }
}
