import Foundation

extension RustModules {
    package static func configurationGatesItem(_ item: SyntaxNode) -> Bool {
        guard item.kind == "attribute_item", let attribute = item.children.first(where: { $0.kind == "attribute" })
        else { return false }
        let name = attribute.children.first { $0.isNamed && !$0.kind.hasSuffix("comment") }?.text
        return configurationGatesItem(
            name.map(identifier),
            arguments: attribute.firstChild(fieldName: "arguments"),
            children: \.children,
            kind: \.kind,
            spelling: { identifier($0.text) }
        )
    }

    /// A cfg_attr only gates its item if one of the attributes it applies is a cfg.
    static func configurationGatesItem<Token>(
        _ name: String?,
        arguments: Token?,
        children: (Token) -> [Token],
        kind: (Token) -> String,
        spelling: (Token) -> String?
    ) -> Bool {
        if name == "cfg" {
            return true
        }
        guard name == "cfg_attr", let arguments else { return false }
        var pending = [arguments]
        while let list = pending.popLast() {
            let tokens = children(list).filter { !kind($0).hasSuffix("comment") }
            for index in tokens.indices.dropLast(2) where kind(tokens[index]) == "," {
                let arguments = tokens[index + 2]
                guard kind(arguments) == "token_tree" else { continue }
                switch spelling(tokens[index + 1]) {
                case "cfg": return true
                case "cfg_attr": pending.append(arguments)
                default: break
                }
            }
        }
        return false
    }
}
