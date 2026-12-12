import FlowDeltaCore
import FlowDeltaParse

/// Reads the variables a macro's raw tokens name, for languages such as Rust whose macros take token trees.
extension BindingWalker {
    /// Reads each name in a token tree that can be a variable: not one after `.` or `::`, before `::` or `!` that
    /// makes it a path or a macro, or before `:` or `=` that makes it a field or argument name.
    mutating func walkTokenTree(_ tree: SyntaxNode) {
        let tokens = tree.children
        for (index, token) in tokens.enumerated() {
            if rules.tokenTreeKinds.contains(token.kind) {
                walkTokenTree(token)
                continue
            }
            guard rules.identifierKinds.contains(token.kind) else { continue }
            let before = index > 0 ? tokens[index - 1].text : ""
            let after = index + 1 < tokens.count ? tokens[index + 1] : nil
            if before == "." || before == "::" {
                continue
            }
            if let after, ["::", "!", ":", "="].contains(after.text) {
                continue
            }
            read([token.text])
        }
    }

    /// Reads the variables a format macro's first string literal names inline: `{total}`, `{total:?}`, and a width
    /// or precision such as `{:width$}` or `{:.digits$}`. `{{` and `}}` are literal braces.
    mutating func readFormatArguments(of macro: SyntaxNode) {
        guard let literal = macro.descendants.first(where: { $0.kind == "string_literal" }) else { return }
        read(LanguageBindingRules.formatArgumentNames(in: literal.text))
    }
}
