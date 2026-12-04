/// Local receiver annotations and where they are visible. Bindings without a usable type still shadow outer ones.
struct MemberReceiverBindings: Sendable {
    struct Binding: Sendable {
        let type: String?
        let annotated: Bool
        let from: Int
        let through: Int
    }

    private let byName: [String: [Binding]]

    init(entity: SourceEntity, language: SourceLanguage) {
        let body = entity.body
        let start = body.range.start.utf16Offset
        let end = body.range.end.utf16Offset
        var result: [String: [Binding]] = [:]
        for (name, type) in Self.parameters(of: entity, language: language) {
            let erased = language == .typescript && type == "any"
            result[name, default: []].append(Binding(
                type: erased ? nil : type, annotated: !erased, from: start, through: end
            ))
        }
        if language != .go {
            var pending = body.children.reversed().map { ($0, end) }
            while let (node, enclosingEnd) = pending.popLast() {
                if Self.functions.contains(node.kind) {
                    continue
                }
                let scopeEnd = Self.scopes.contains(node.kind) ? node.range.end.utf16Offset : enclosingEnd
                let binding = Self.localBinding(in: node, language: language)
                if let (name, annotation) = binding, MemberReferences.isIdentifier(name) {
                    result[name, default: []].append(Binding(
                        type: annotation.flatMap { Self.typeName(MemberDeclarations.leaves(of: $0).map(\.text)) },
                        annotated: annotation != nil,
                        from: node.range.end.utf16Offset,
                        through: scopeEnd
                    ))
                }
                pending.append(contentsOf: node.children.reversed().map { ($0, scopeEnd) })
            }
        }
        byName = result
    }

    func binding(named name: String, at offset: Int) -> Binding? {
        byName[name]?.last { $0.from <= offset && offset < $0.through }
    }

    static func parameterNames(of entity: SourceEntity) -> [String] {
        entity.parameterNames ?? parameters(of: entity, language: .swift).map(\.0)
    }

    /// The type of an explicitly typed Go binding or one initialized with a composite literal.
    static func goType(in node: SyntaxNode) -> String? {
        if let declared = node.firstChild(fieldName: "type") {
            return typeName(MemberDeclarations.leaves(of: declared).map(\.text))
        }
        let value = node.firstChild(fieldName: "value")
        let literal = value?.kind == "expression_list" ? value?.children.first(where: \.isNamed) : value
        guard literal?.kind == "composite_literal", let type = literal?.firstChild(fieldName: "type")
        else { return nil }
        return typeName(MemberDeclarations.leaves(of: type).map(\.text))
    }

    static func goParameters(of entity: SourceEntity) -> [String: String] {
        guard let header = entity.declarationHeader else { return [:] }
        let names = Set(entity.parameterNames ?? [])
        var result: [String: String] = [:]
        var clause: [String] = []
        var waiting: [String] = []
        var depth = 0
        for token in header {
            switch token {
            case "(":
                depth += 1
            case ")":
                if depth == 1 {
                    storeGoParameter(clause, named: names, waiting: &waiting, result: &result)
                    clause.removeAll()
                    waiting.removeAll()
                }
                depth -= 1
            case "," where depth == 1:
                storeGoParameter(clause, named: names, waiting: &waiting, result: &result)
                clause.removeAll()
            default:
                if depth == 1 {
                    clause.append(token)
                }
            }
        }
        return result
    }

    private static func storeGoParameter(
        _ clause: [String], named names: Set<String>, waiting: inout [String], result: inout [String: String]
    ) {
        guard let name = clause.first, names.contains(name) else { return }
        if clause.count == 1 {
            waiting.append(name)
        } else if let type = typeName(Array(clause.dropFirst())) {
            for parameter in waiting + [name] where result[parameter] == nil {
                result[parameter] = type
            }
            waiting.removeAll()
        } else {
            waiting.removeAll()
        }
    }

    /// Simple parameter annotations as present in the saved declaration header.
    private static func parameters(of entity: SourceEntity, language: SourceLanguage) -> [(String, String?)] {
        guard MemberDeclarations.isCallable(entity.kind), language != .go,
              let header = entity.declarationHeader, let open = parameterStart(in: header)
        else { return [] }
        var depth = 0
        var start = open + 1
        var result: [(String, String?)] = []
        for index in header.indices.dropFirst(start) {
            let token = header[index]
            if depth == 0, token == "," || token == ")" {
                let parameter = header[start ..< index]
                if let colon = parameter.firstIndex(of: ":") {
                    var nameTokens = parameter[..<colon]
                    if nameTokens.last == "?" {
                        nameTokens = nameTokens.dropLast()
                    }
                    if let name = nameTokens.last.map(MemberReferences.identifier),
                       name != "_", MemberReferences.isIdentifier(name)
                    {
                        let type = typeName(Array(parameter[(colon + 1)...].prefix { $0 != "=" }))
                        result.append((name, type))
                    }
                }
                if token == ")" {
                    break
                }
                start = index + 1
            }
            if ["(", "[", "{", "<"].contains(token) {
                depth += 1
            }
            if [")", "]", "}", ">"].contains(token), depth > 0 {
                depth -= 1
            }
        }
        return result
    }

    private static func parameterStart(in tokens: [String]) -> Int? {
        var index = 0
        while index < tokens.count {
            if tokens[index] == "(" {
                return index
            }
            if tokens[index] != "@" {
                index += 1
                continue
            }
            index += 2
            guard index < tokens.count, tokens[index] == "(" else { continue }
            var depth = 0
            repeat {
                depth += tokens[index] == "(" ? 1 : tokens[index] == ")" ? -1 : 0
                index += 1
            } while depth > 0 && index < tokens.count
        }
        return nil
    }

    private static func typeName(_ tokens: [String]) -> String? {
        var parts = tokens.drop { $0 == ":" || $0 == "*" || $0 == "inout" }
        while let last = parts.last, last == "?" || last == "!" {
            parts = parts.dropLast()
        }
        if let generic = parts.firstIndex(of: "<"), parts.last == ">" {
            parts = parts[..<generic]
        }
        guard !parts.isEmpty, parts.count % 2 == 1 else { return nil }
        let name = parts.map(MemberReferences.identifier)
        guard name.enumerated().allSatisfy({ index, part in
            index.isMultiple(of: 2) ? MemberReferences.isIdentifier(part) : part == "."
        }) else { return nil }
        return name.joined()
    }

    private static func localBinding(in node: SyntaxNode, language: SourceLanguage) -> (String, SyntaxNode?)? {
        let name: SyntaxNode?
        let annotation: SyntaxNode?
        switch language {
        case .swift where node.kind == "property_declaration":
            name = node.firstChild(fieldName: "name")?.firstDescendant(kind: "simple_identifier")
            annotation = node.children.first { $0.kind == "type_annotation" }
        case .typescript where node.kind == "variable_declarator", .javascript where node.kind == "variable_declarator":
            name = node.firstChild(fieldName: "name")
            annotation = node.firstChild(fieldName: "type")
        case .python where node.kind == "assignment":
            name = node.firstChild(fieldName: "left")
            annotation = node.firstChild(fieldName: "type")
        default:
            return nil
        }
        guard let name, name.kind == "identifier" || name.kind == "simple_identifier" else { return nil }
        return (MemberReferences.identifier(name.text), annotation)
    }

    private static let functions: Set<String> = [
        "arrow_function", "function_declaration", "function_definition", "function_expression", "lambda",
        "lambda_literal", "method_definition"
    ]
    private static let scopes: Set<String> = [
        "block", "for_statement", "if_statement", "lambda_literal", "statement_block", "statements", "while_statement"
    ]
}
