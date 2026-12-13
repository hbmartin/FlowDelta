extension LanguageProfile {
    /// Rust binds names with `let`, `if let`, `while let`, `for` and `match` patterns and closure parameters; a
    /// `let` declares a new name that shadows any other until its block ends. A closure and an async block read
    /// the outer names they capture, and what they bind, write or return stays their own.
    static let rustBindingRules = LanguageBindingRules(
        identifierKinds: ["identifier", "self", "shorthand_field_identifier"],
        ignoredNames: ["_"],
        targetFields: [
            "assignment_expression": "left", "compound_assignment_expr": "left", "let_declaration": "pattern",
            "let_condition": "pattern"
        ],
        compoundKinds: ["compound_assignment_expr"],
        operatorAssignmentKinds: [],
        declarationKinds: [],
        aliasKinds: [],
        targetGroupKinds: [
            "tuple_pattern", "tuple_struct_pattern", "struct_pattern", "field_pattern", "mut_pattern", "ref_pattern",
            "captured_pattern", "or_pattern", "slice_pattern", "reference_pattern", "tuple_expression"
        ],
        nonLocalKinds: [],
        scopedKinds: ["closure_expression", "async_block"],
        scopedBindingFields: ["parameters"],
        nestedDeclarationKinds: [
            "function_item", "struct_item", "enum_item", "union_item", "trait_item", "impl_item", "mod_item",
            "const_item", "static_item", "type_item", "use_declaration", "macro_definition", "extern_crate_declaration"
        ],
        definitionTimeKinds: [],
        definitionTimeFields: [],
        memberFields: ["field_expression": "field", "macro_invocation": "macro"],
        keyedKinds: [],
        typeFields: ["type", "return_type", "trait", "type_arguments", "type_parameters"],
        valueFields: ["let_declaration": "value"],
        comprehensionClauseKinds: [],
        evaluatedKeyLiterals: [:],
        bareReturnKinds: [],
        declaringOperators: [],
        blockScopeKinds: ["block", "if_expression", "while_expression", "for_expression", "match_arm"],
        declaringKinds: ["let_declaration", "let_condition"],
        opaqueKinds: [
            "scoped_identifier", "scoped_type_identifier", "label", "lifetime", "attribute_item",
            "inner_attribute_item"
        ],
        capitalizedPatternNamesAreConstants: true,
        tokenTreeKinds: ["token_tree"],
        formatMacros: [
            "assert", "assert_eq", "assert_ne", "debug_assert", "debug_assert_eq", "debug_assert_ne", "eprint",
            "eprintln", "format", "format_args", "panic", "print", "println", "todo", "unimplemented", "unreachable",
            "write", "writeln"
        ]
    )
}

extension LanguageBindingRules {
    /// The variables a Rust format string names inline: `{total}`, `{total:?}`, and a width or precision such as
    /// `{:width$}` or `{:.digits$}`. `{{` and `}}` are literal braces.
    public static func formatArgumentNames(in text: String) -> Set<String> {
        var names: Set<String> = []
        var characters = Substring(text)
        while let open = characters.firstIndex(of: "{") {
            let next = characters.index(after: open)
            if next < characters.endIndex, characters[next] == "{" {
                characters = characters[characters.index(after: next)...]
                continue
            }
            guard let close = characters[next...].firstIndex(of: "}") else { break }
            let placeholder = characters[next ..< close]
            let colon = placeholder.firstIndex(of: ":")
            let argument = placeholder[..<(colon ?? placeholder.endIndex)]
            if isIdentifier(argument) {
                names.insert(String(argument))
            }
            if let colon {
                let specification = placeholder[placeholder.index(after: colon)...]
                for piece in specification.split(separator: "$", omittingEmptySubsequences: false).dropLast() {
                    let name = piece.reversed().prefix { $0 == "_" || $0.isLetter || $0.isNumber }
                    var spelling = String(name.reversed())
                    if spelling.first == "0", spelling.dropFirst().first?.isNumber == false {
                        spelling.removeFirst()
                    }
                    if isIdentifier(Substring(spelling)) {
                        names.insert(spelling)
                    }
                }
            }
            characters = characters[characters.index(after: close)...]
        }
        return names
    }

    private static func isIdentifier(_ text: Substring) -> Bool {
        guard let first = text.first, first == "_" || first.isLetter, text != "_" else { return false }
        return text.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }
}
