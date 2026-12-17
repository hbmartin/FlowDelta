import FlowDeltaCore

extension CallGraphBuilder {
    /// A Rust `call_expression` whose callee is a name (`total(x)`), a method (`cart.total()`), a path
    /// (`Cart::new()`, `Self::helper()`, `crate::cart::total()`) or any of these with a turbofish (`parse::<u8>()`),
    /// with its argument count. A path names its callee as a member of the path before it.
    static func rustCallSite(of node: SyntaxNode) -> CallSite? {
        guard node.kind == "call_expression", var callee = node.firstChild(fieldName: "function") else { return nil }
        if callee.kind == "generic_function", let function = callee.firstChild(fieldName: "function") {
            callee = function
        }
        var site: CallSite
        switch callee.kind {
        case "identifier":
            site = CallSite(name: RustModules.identifier(callee.text), shape: .bare, labels: nil)
        case "field_expression":
            guard let name = callee.firstChild(fieldName: "field"), name.kind == "field_identifier" else { return nil }
            site = CallSite(
                name: RustModules.identifier(name.text),
                shape: .member(
                    nameOffset: name.range.start.utf16Offset,
                    operand: rustOperand(callee.firstChild(fieldName: "value"))
                ),
                labels: nil
            )
        case "scoped_identifier":
            guard let name = callee.firstChild(fieldName: "name"), name.kind == "identifier" else { return nil }
            let path = callee.firstChild(fieldName: "path").map(rustPathText)
                ?? (callee.children.first?.text == "::" ? "::" : nil)
            site = CallSite(
                name: RustModules.identifier(name.text),
                shape: path.map { .member(nameOffset: name.range.start.utf16Offset, operand: $0) } ?? .bare,
                labels: nil
            )
            site.isRustPath = path != nil
        default:
            return nil
        }
        let arguments = node.firstChild(fieldName: "arguments")?.children.filter {
            $0.isNamed && $0.kind != "comment" && $0.kind != "attribute_item"
        }
        site.arity = arguments.map { CallArity(count: $0.count, spreads: false, isOneCall: false) }
        return site
    }

    /// The calls a macro's tokens spell: `name(…)`, `value.name(…)` and `Path::name(…)`, at the offset of `name`.
    /// Only the tree's own tokens are read; a nested tree is read when the walk reaches it.
    static func rustMacroCallSites(in tree: SyntaxNode) -> [CallSite] {
        let tokens = tree.children
        var sites: [CallSite] = []
        for index in tokens.indices.dropLast() where tokens[index].kind == "identifier" {
            let name = tokens[index]
            let arguments = tokens[index + 1]
            guard arguments.kind == "token_tree", arguments.children.first?.text == "(" else { continue }
            let before = index > 0 ? tokens[index - 1].text : nil
            var site: CallSite
            switch before {
            case ".":
                let operand = index > 1 && ["identifier", "self"].contains(tokens[index - 2].kind)
                    && (index < 3 || tokens[index - 3].text != ".") ? tokens[index - 2].text : nil
                site = CallSite(
                    name: name.text,
                    shape: .member(nameOffset: name.range.start.utf16Offset, operand: operand),
                    labels: nil
                )
            case "::":
                var start = index - 1
                while start >= 1, tokens[start].text == "::",
                      ["identifier", "self", "super", "crate"].contains(tokens[start - 1].kind)
                {
                    start -= 2
                }
                let pathStart = start + 1
                let pathEnd = index - 1
                let path = pathStart < pathEnd ? tokens[pathStart ..< pathEnd].map(\.text).joined() : "::"
                site = CallSite(
                    name: name.text,
                    shape: .member(nameOffset: name.range.start.utf16Offset, operand: path),
                    labels: nil
                )
                site.isRustPath = true
            default:
                site = CallSite(name: name.text, shape: .bare, labels: nil)
            }
            site.offset = name.range.start.utf16Offset
            site.arity = tokenArgumentCount(arguments).map {
                CallArity(count: $0, spreads: false, isOneCall: false)
            }
            sites.append(site)
        }
        return sites
    }

    /// The number of comma-separated arguments in a parenthesized token tree, a trailing comma aside.
    private static func tokenArgumentCount(_ tree: SyntaxNode) -> Int? {
        let inner = tree.children.dropFirst().dropLast().filter { $0.kind != "comment" }
        guard !inner.isEmpty else { return 0 }
        if inner.contains(where: { ["|", "||", "<", ">", ">>"].contains($0.kind) }) {
            return nil
        }
        let commas = inner.filter { !$0.isNamed && $0.text == "," }.count
        return inner.last?.text == "," ? commas : commas + 1
    }

    /// A method call's receiver when it is a name or `self`, in parentheses or borrowed or both, as `x` is in
    /// `(&x).total()`, which reads the binding that says where the receiver's type is written.
    private static func rustOperand(_ value: SyntaxNode?) -> String? {
        var value = value
        while let current = value {
            if current.kind == "parenthesized_expression" {
                value = current.children.first { $0.isNamed && !$0.kind.hasSuffix("comment") }
            } else if current.kind == "reference_expression" {
                value = current.firstChild(fieldName: "value")
            } else {
                break
            }
        }
        guard let value, value.kind == "identifier" || value.kind == "self" else { return nil }
        return value.text
    }

    /// A path's text without spaces or type arguments, such as `crate::cart` or `Vec` for `Vec::<u8>`.
    static func rustPathText(_ path: SyntaxNode) -> String {
        switch path.kind {
        case "bracketed_type":
            return path.text
        case "scoped_identifier", "scoped_type_identifier":
            let name = path.firstChild(fieldName: "name")?.text ?? ""
            if let owner = path.firstChild(fieldName: "path") {
                return rustPathText(owner) + "::" + name
            }
            return path.children.first?.text == "::" ? "::" + name : name
        default:
            return path.text.filter { !$0.isWhitespace }
        }
    }
}
