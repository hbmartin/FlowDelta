import FlowDeltaCore
import FlowDeltaParse

extension BindingWalker {
    /// Reads variable names in token trees without treating member names, paths, or named arguments as uses.
    mutating func walkTokenTree(_ tree: SyntaxNode) {
        let tokens = tree.children
        for (index, token) in tokens.enumerated() {
            if rules.tokenTreeKinds.contains(token.kind) {
                if index >= 2, tokens[index - 1].text == "!" {
                    readFormatTokens(token, named: tokens[index - 2].text)
                }
                walkTokenTree(token)
                continue
            }
            guard rules.identifierKinds.contains(token.kind) else { continue }
            let before = index > 0 ? tokens[index - 1].text : ""
            let after = index + 1 < tokens.count ? tokens[index + 1].text : ""
            if [".", "::"].contains(before) || ["::", "!", ":", "="].contains(after) {
                continue
            }
            read([token.text])
        }
    }

    mutating func readFormatArguments(of macro: SyntaxNode, named name: String) {
        guard let tokens = macro.children.first(where: { rules.tokenTreeKinds.contains($0.kind) }) else { return }
        readFormatTokens(tokens, named: name)
    }

    private mutating func readFormatTokens(_ tree: SyntaxNode, named name: String) {
        let path = RustModules.pathSegments(name)
        guard let macro = path.last, rules.formatMacros.contains(macro),
              path.count == 1 || path.count == 2 && ["std", "core"].contains(path[0])
        else { return }
        let formatPosition = switch macro {
        case "assert", "debug_assert", "write", "writeln": 1
        case "assert_eq", "assert_ne", "debug_assert_eq", "debug_assert_ne": 2
        default: 0
        }
        let tokens = tree.children.dropFirst().dropLast().filter { $0.kind != "comment" }
        let arguments = tokens.split { $0.kind == "," }
        guard arguments.indices.contains(formatPosition) else { return }
        let format = arguments[formatPosition]
        guard format.count == 1, let literal = format.first,
              literal.kind == "string_literal" || literal.kind == "raw_string_literal"
        else { return }
        let explicit = Set(arguments.dropFirst(formatPosition + 1).compactMap { argument in
            guard let token = argument.first, rules.identifierKinds.contains(token.kind),
                  argument.dropFirst().first?.kind == "="
            else { return nil as String? }
            return RustModules.identifier(token.text)
        })
        read(LanguageBindingRules.formatArgumentNames(in: literal.text).subtracting(explicit))
    }
}
