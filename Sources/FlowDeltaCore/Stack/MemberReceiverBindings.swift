/// Local receiver annotations and where they are visible. Bindings without a usable type still shadow outer ones.
package struct MemberReceiverBindings: Sendable {
    struct Binding: Sendable {
        let type: String?
        let annotated: Bool
        let from: Int
        let through: Int
        let scopeStart: Int?
    }

    private let byName: [String: [Binding]]

    package init(entity: SourceEntity, language: SourceLanguage, typeNames: MemberTypeNames) {
        let body = entity.body
        let start = body.range.start.utf16Offset
        let end = body.range.end.utf16Offset
        var result: [String: [Binding]] = [:]
        let parameters: [(String, String?)] = if language == .go {
            Self.goParameterBindings(of: entity)
        } else {
            Self.parameters(of: entity, language: language)
        }
        for (name, type) in parameters {
            let erased = language == .typescript && type == "any"
            result[name, default: []].append(Binding(
                type: erased ? nil : type,
                annotated: !erased,
                from: start,
                through: end,
                scopeStart: language == .go ? start : nil
            ))
        }
        Self.collect(in: body, language: language, path: entity.path, typeNames: typeNames, bindings: &result)
        byName = result
    }

    package func contains(_ name: String, at offset: Int) -> Bool {
        binding(named: name, at: offset) != nil
    }

    func binding(named name: String, at offset: Int) -> Binding? {
        byName[name]?.last { $0.from <= offset && offset < $0.through }
    }

    private static func collect(
        in body: SyntaxNode,
        language: SourceLanguage,
        path: String,
        typeNames: MemberTypeNames,
        bindings: inout [String: [Binding]]
    ) {
        let bodyScope = body.range.start.utf16Offset ..< body.range.end.utf16Offset
        var pending: [(SyntaxNode, Range<Int>, SyntaxNode?)] = body.children.reversed().map { ($0, bodyScope, nil) }
        while let (node, enclosingScope, switchAlias) = pending.popLast() {
            if functions.contains(node.kind) {
                continue
            }
            let scope = scopes.contains(node.kind)
                ? node.range.start.utf16Offset ..< node.range.end.utf16Offset : enclosingScope
            let start = node.range.end.utf16Offset
            let range = start ..< max(start, scope.upperBound)
            if let (name, annotation) = localBinding(in: node, language: language) {
                let type = annotation.flatMap { typeName(MemberDeclarations.leaves(of: $0).map(\.text)) }
                let erased = language == .typescript && type == "any"
                let shadows = bindings[name]?.contains { $0.from <= start && start < $0.through } == true
                bind(
                    name,
                    type: erased ? nil : type,
                    known: shadows || annotation != nil && !erased,
                    in: range,
                    into: &bindings
                )
            }
            switch language {
            case .go:
                if let switchAlias, node.kind == "type_case" || node.kind == "default_case" {
                    bindGoTypeSwitch(switchAlias, in: node, into: &bindings)
                }
                collectGo(
                    node,
                    in: range,
                    scopeStart: scope.lowerBound,
                    path: path,
                    typeNames: typeNames,
                    into: &bindings
                )
            case .swift:
                collectSwift(node, through: enclosingScope.upperBound, into: &bindings)
            case .typescript, .javascript:
                collectScript(node, into: &bindings)
            case .python:
                break
            }
            let alias = language == .go && node.kind == "type_switch_statement"
                ? node.firstChild(fieldName: "alias") : nil
            pending.append(contentsOf: node.children.reversed().map { ($0, scope, alias) })
        }
    }

    private static func bind(
        _ name: String,
        type: String?,
        known: Bool = true,
        in range: Range<Int>,
        scopeStart: Int? = nil,
        into bindings: inout [String: [Binding]]
    ) {
        guard !range.isEmpty, name != "_", MemberReferences.isIdentifier(name) else { return }
        bindings[name, default: []].append(Binding(
            type: type, annotated: known, from: range.lowerBound, through: range.upperBound, scopeStart: scopeStart
        ))
    }

    private static func bindNested(
        _ name: String,
        type: String?,
        explicitlyTyped: Bool = false,
        in range: Range<Int>,
        into bindings: inout [String: [Binding]]
    ) {
        let shadows = bindings[name]?.contains { $0.from <= range.lowerBound && range.lowerBound < $0.through } == true
        bind(name, type: type, known: explicitlyTyped || shadows, in: range, into: &bindings)
    }

    private static func collectGo(
        _ node: SyntaxNode,
        in range: Range<Int>,
        scopeStart: Int,
        path: String,
        typeNames: MemberTypeNames,
        into bindings: inout [String: [Binding]]
    ) {
        let names: [SyntaxNode]
        let values: [SyntaxNode]
        switch node.kind {
        case "var_spec", "const_spec":
            names = node.children.filter { $0.fieldName == "name" }
            values = expressionList(node.firstChild(fieldName: "value"))
        case "short_var_declaration", "range_clause", "receive_statement":
            guard node.children.contains(where: { !$0.isNamed && $0.text == ":=" }) else { return }
            names = expressionList(node.firstChild(fieldName: "left"))
            values = node.kind == "short_var_declaration" ? expressionList(node.firstChild(fieldName: "right")) : []
        default:
            return
        }
        let declared = node.firstChild(fieldName: "type").flatMap(goNamedType(of:))
        for (index, name) in names.enumerated() where name.kind == "identifier" {
            // Go's short declaration reuses variables already declared in this block, including parameters
            // in the function body. Their types cannot change through assignment.
            if node.kind == "short_var_declaration", bindings[name.text]?.last(where: {
                $0.from <= range.lowerBound && range.lowerBound < $0.through
            })?.scopeStart == scopeStart {
                continue
            }
            let inferred = names.count == values.count
                ? goInitializerType(values[index], path: path, typeNames: typeNames, bindings: bindings)
                : nil
            bind(name.text, type: declared ?? inferred, in: range, scopeStart: scopeStart, into: &bindings)
        }
    }

    /// Enter each case after the initializer so the narrower guard alias takes precedence within the case.
    private static func bindGoTypeSwitch(
        _ aliasList: SyntaxNode, in branch: SyntaxNode, into bindings: inout [String: [Binding]]
    ) {
        let aliases = expressionList(aliasList)
        guard aliases.count == 1, let alias = aliases.first, alias.kind == "identifier",
              let colon = branch.children.first(where: { !$0.isNamed && $0.text == ":" })
        else { return }
        let types = branch.children.filter { $0.fieldName == "type" && $0.isNamed }
        let type = types.count == 1 ? types.first.flatMap(goNamedType(of:)) : nil
        let range = colon.range.end.utf16Offset ..< branch.range.end.utf16Offset
        bind(alias.text, type: type, in: range, scopeStart: branch.range.start.utf16Offset, into: &bindings)
    }

    private static func expressionList(_ node: SyntaxNode?) -> [SyntaxNode] {
        guard let node else { return [] }
        return node.kind == "expression_list" ? node.children.filter(\.isNamed) : [node]
    }

    private static func goInitializerType(
        _ node: SyntaxNode, path: String, typeNames: MemberTypeNames, bindings: [String: [Binding]]
    ) -> String? {
        let value = node.kind == "unary_expression" && node.firstChild(fieldName: "operator")?.text == "&"
            ? node.firstChild(fieldName: "operand") ?? node
            : node
        if value.kind == "composite_literal", let type = value.firstChild(fieldName: "type") {
            return goNamedType(of: type)
        }
        guard value.kind == "call_expression", let callee = value.firstChild(fieldName: "function"),
              callee.kind == "identifier", bindings[callee.text]?.contains(where: {
                  let offset = callee.range.start.utf16Offset
                  return $0.from <= offset && offset < $0.through
              }) != true
        else { return nil }
        return typeNames.goResult(of: callee.text, in: path)
    }

    private static func collectSwift(
        _ node: SyntaxNode, through end: Int, into bindings: inout [String: [Binding]]
    ) {
        if node.kind == "lambda_literal", let body = node.children.first(where: { $0.kind == "statements" }),
           let signature = node.firstChild(fieldName: "type")
        {
            let range = body.range.start.utf16Offset ..< body.range.end.utf16Offset
            let parameters = signature.firstDescendant(kind: "lambda_function_type_parameters")
            for parameter in parameters?.children ?? [] where parameter.kind == "lambda_parameter" {
                guard let name = parameter.firstChild(fieldName: "name") else { continue }
                let leaves = MemberDeclarations.leaves(of: parameter)
                let colon = leaves.firstIndex { $0.text == ":" }
                let type = colon.flatMap {
                    typeName(leaves.dropFirst($0 + 1).map(\.text))
                }
                bindNested(
                    MemberReferences.identifier(name.text),
                    type: type,
                    explicitlyTyped: colon != nil,
                    in: range,
                    into: &bindings
                )
            }
            return
        }
        guard ["for_statement", "if_statement", "guard_statement", "while_statement"].contains(node.kind),
              let opening = node.children.firstIndex(where: { !$0.isNamed && $0.text == "{" }),
              let closing = node.children[(opening + 1)...].first(where: { !$0.isNamed && $0.text == "}" })
        else { return }
        let header = node.children[..<opening]
        for (index, child) in header.enumerated() {
            if child.fieldName == "item" {
                let start = node.firstChild(fieldName: "collection")?.range.end.utf16Offset
                    ?? node.children[opening].range.end.utf16Offset
                let range = start ..< closing.range.start.utf16Offset
                for name in MemberDeclarations.leaves(of: child) where name.fieldName == "bound_identifier" {
                    bindNested(MemberReferences.identifier(name.text), type: nil, in: range, into: &bindings)
                }
            } else if child.fieldName == "bound_identifier" {
                let following = header.dropFirst(index + 1)
                let initializer = following.first?.text == "=" ? following.dropFirst().first : child
                let source = initializer.flatMap { $0.kind == "simple_identifier" ? $0.text : nil }
                let offset = child.range.start.utf16Offset
                let type = source.flatMap {
                    bindings[MemberReferences.identifier($0)]?.last { $0.from <= offset && offset < $0.through }?.type
                }
                let name = MemberReferences.identifier(child.text)
                let start = initializer?.range.end.utf16Offset ?? child.range.end.utf16Offset
                if node.kind == "guard_statement" {
                    let otherwise = header.first { !$0.isNamed && $0.text == "else" }
                    let conditionEnd = otherwise?.range.start.utf16Offset ?? node.children[opening].range.start
                        .utf16Offset
                    bindNested(name, type: type, in: start ..< conditionEnd, into: &bindings)
                    bindNested(name, type: type, in: node.range.end.utf16Offset ..< end, into: &bindings)
                } else {
                    bindNested(name, type: type, in: start ..< closing.range.start.utf16Offset, into: &bindings)
                }
            }
        }
    }

    private static func collectScript(_ node: SyntaxNode, into bindings: inout [String: [Binding]]) {
        guard let body = node.firstChild(fieldName: "body") else { return }
        let range = body.range.start.utf16Offset ..< body.range.end.utf16Offset
        if node.kind == "for_in_statement", let declaration = node.firstChild(fieldName: "kind"),
           ["let", "const", "var"].contains(declaration.text), let left = node.firstChild(fieldName: "left")
        {
            bindScriptPattern(left, type: nil, in: range, into: &bindings)
        }
        guard node.kind == "arrow_function" || node.kind == "function_expression" else { return }
        let parameters = node.firstChild(fieldName: "parameters")?.children.filter(\.isNamed)
            ?? node.firstChild(fieldName: "parameter").map { [$0] } ?? []
        for parameter in parameters {
            let pattern = parameter.firstChild(fieldName: "pattern") ?? parameter
            let annotation = parameter.firstChild(fieldName: "type")
            let type = annotation.flatMap {
                typeName(MemberDeclarations.leaves(of: $0).map(\.text))
            }
            bindScriptPattern(
                pattern,
                type: type == "any" ? nil : type,
                explicitlyTyped: annotation != nil && type != "any",
                in: range,
                into: &bindings
            )
        }
    }

    private static func bindScriptPattern(
        _ pattern: SyntaxNode,
        type: String?,
        explicitlyTyped: Bool = false,
        in range: Range<Int>,
        into bindings: inout [String: [Binding]]
    ) {
        switch pattern.kind {
        case "identifier", "shorthand_property_identifier_pattern":
            bindNested(pattern.text, type: type, explicitlyTyped: explicitlyTyped, in: range, into: &bindings)
        case "object_pattern", "array_pattern", "rest_pattern":
            for child in pattern.children where child.isNamed {
                bindScriptPattern(child, type: nil, in: range, into: &bindings)
            }
        case "assignment_pattern", "object_assignment_pattern", "pair_pattern":
            if let child = pattern.firstChild(fieldName: pattern.kind == "pair_pattern" ? "value" : "left") {
                bindScriptPattern(child, type: nil, in: range, into: &bindings)
            }
        default:
            break
        }
    }

    static func parameterNames(of entity: SourceEntity) -> [String] {
        entity.parameterNames ?? parameters(of: entity, language: .swift).map(\.0)
    }

    /// The type of an explicitly typed Go binding or one initialized with a composite literal.
    static func goType(in node: SyntaxNode) -> String? {
        if let declared = node.firstChild(fieldName: "type") {
            return goNamedType(of: declared)
        }
        let value = node.firstChild(fieldName: "value")
        let literal = value?.kind == "expression_list" ? value?.children.first(where: \.isNamed) : value
        guard literal?.kind == "composite_literal", let type = literal?.firstChild(fieldName: "type")
        else { return nil }
        return goNamedType(of: type)
    }

    static func goNamedType(of node: SyntaxNode) -> String? {
        goNamedType(MemberDeclarations.leaves(of: node).map(\.text))
    }

    private static func goNamedType(_ tokens: [String]) -> String? {
        if let arguments = tokens.firstIndex(of: "["), tokens.last == "]" {
            return typeName(Array(tokens[..<arguments]))
        }
        return typeName(tokens)
    }

    private static func goParameterBindings(of entity: SourceEntity) -> [(String, String?)] {
        let types = goParameters(of: entity)
        return (entity.parameterNames ?? []).map { ($0, types[$0]) }
    }

    private static func goParameters(of entity: SourceEntity) -> [String: String] {
        guard let header = entity.declarationHeader else { return [:] }
        let names = Set(entity.parameterNames ?? [])
        var result: [String: String] = [:]
        var clause: [String] = []
        var waiting: [String] = []
        var depth = 0
        var bracketDepth = 0
        for token in header {
            if token == "[" {
                bracketDepth += 1
            }
            if token == "]" {
                bracketDepth -= 1
            }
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
            case "," where depth == 1 && bracketDepth == 0:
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
        } else if let type = goNamedType(Array(clause.dropFirst())) {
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
        "func_literal", "function_declaration", "function_definition", "lambda", "method_definition"
    ]
    private static let scopes: Set<String> = [
        "block", "communication_case", "default_case", "expression_case", "expression_switch_statement",
        "for_statement", "if_statement", "select_statement", "statement_block", "statements", "type_case",
        "type_switch_statement", "while_statement"
    ]
}
