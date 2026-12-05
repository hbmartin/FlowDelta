/// Local receiver annotations and where they are visible. Bindings without a usable type still shadow outer ones.
package struct MemberReceiverBindings: Sendable {
    enum Evidence: Sendable {
        case annotated, known, variable, weak
    }

    struct Binding: Sendable {
        let hint: ReceiverTypeHint
        let evidence: Evidence
        let from: Int
        let through: Int
        let scopeStart: Int?

        var type: String? {
            hint.type
        }

        var hasAnnotation: Bool {
            evidence == .annotated
        }

        func receiver(named name: String) -> MemberReceiver {
            if let type {
                return .type(type)
            }
            switch evidence {
            case .annotated, .known: return .opaque
            case .variable: return .variable(name)
            case .weak: return .weakLocal
            }
        }
    }

    private let byName: [String: [Binding]]

    package init(entity: SourceEntity, language: SourceLanguage, typeNames: MemberTypeNames) {
        let body = entity.body
        let start = body.range.start.utf16Offset
        let end = body.range.end.utf16Offset
        var result: [String: [Binding]] = [:]
        let parameters: [(String, ReceiverTypeHint)] = if language == .go {
            Self.goParameterBindings(of: entity)
        } else {
            Self.parameters(of: entity, language: language)
        }
        for (name, hint) in parameters {
            let erased = language == .typescript && hint.type == "any"
            result[name, default: []].append(Binding(
                hint: erased ? ReceiverTypeHint() : hint,
                evidence: erased ? .variable : .annotated,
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
                if let nested = bindNestedCallable(node, language: language, into: &bindings) {
                    let range = nested.range.utf16Range
                    pending.append(contentsOf: nested.children.reversed().map { ($0, range, nil) })
                }
                continue
            }
            let scope = scopes.contains(node.kind)
                ? node.range.start.utf16Offset ..< node.range.end.utf16Offset : enclosingScope
            let start = node.range.end.utf16Offset
            let range = start ..< max(start, scope.upperBound)
            if let (name, annotation) = localBinding(in: node, language: language) {
                let hint = annotation.map { ReceiverTypeHint.read(
                    MemberDeclarations.leaves(of: $0).map(\.text),
                    language: language
                ) }
                let erased = language == .typescript && hint?.type == "any"
                let shadows = bindings[name]?.contains { $0.from <= start && start < $0.through } == true
                let value = node.firstChild(fieldName: "value") ?? node.firstChild(fieldName: "right")
                addBinding(
                    name,
                    hint: erased ? ReceiverTypeHint() : hint ?? inferredLiteral(value, language: language),
                    evidence: annotation != nil && !erased ? .annotated : shadows ? .known : .variable,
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
                collectScript(node, through: enclosingScope.upperBound, language: language, into: &bindings)
            case .python:
                collectPython(node, through: enclosingScope.upperBound, into: &bindings)
            }
            let alias = language == .go && node.kind == "type_switch_statement"
                ? node.firstChild(fieldName: "alias") : nil
            pending.append(contentsOf: node.children.reversed().map { ($0, scope, alias) })
        }
    }

    static func bind(
        _ name: String,
        type: String?,
        known: Bool = true,
        in range: Range<Int>,
        scopeStart: Int? = nil,
        into bindings: inout [String: [Binding]]
    ) {
        addBinding(
            name,
            hint: ReceiverTypeHint(type: type),
            evidence: known ? .known : .variable,
            in: range,
            scopeStart: scopeStart,
            into: &bindings
        )
    }

    static func addBinding(
        _ name: String,
        hint: ReceiverTypeHint,
        evidence: Evidence,
        in range: Range<Int>,
        scopeStart: Int? = nil,
        into bindings: inout [String: [Binding]]
    ) {
        guard !range.isEmpty, name != "_", MemberReferences.isIdentifier(name) else { return }
        bindings[name, default: []].append(Binding(
            hint: hint,
            evidence: evidence,
            from: range.lowerBound,
            through: range.upperBound,
            scopeStart: scopeStart
        ))
    }

    static func bindNested(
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
        let declared = node.firstChild(fieldName: "type")
        let explicit = declared
            .map { ReceiverTypeHint.read(MemberDeclarations.leaves(of: $0).map(\.text), language: .go) }
        let inferred = goBindingTypes(in: node, values: values, path: path, typeNames: typeNames, bindings: bindings)
        for (index, name) in names.enumerated() where name.kind == "identifier" {
            // Go's short declaration reuses variables already declared in this block, including parameters
            // in the function body. Their types cannot change through assignment.
            let former = bindings[name.text]?.last {
                $0.from <= range.lowerBound && range.lowerBound < $0.through
            }
            if node.kind == "short_var_declaration", former?.scopeStart == scopeStart {
                continue
            }
            let hint = explicit ?? (inferred.count == names.count ? inferred[index] : ReceiverTypeHint())
            addBinding(
                name.text,
                hint: hint,
                evidence: former == nil && declared == nil && hint.iteration == nil ? .weak : .known,
                in: range,
                scopeStart: scopeStart,
                into: &bindings
            )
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

    private static func goBindingTypes(
        in node: SyntaxNode,
        values: [SyntaxNode],
        path: String,
        typeNames: MemberTypeNames,
        bindings: [String: [Binding]]
    ) -> [ReceiverTypeHint] {
        if node.kind == "range_clause", let source = node.firstChild(fieldName: "right") {
            let types = goInitializerTypes(source, path: path, typeNames: typeNames, bindings: bindings)
            guard types.count == 1, let iteration = types.first?.iteration else { return [] }
            let count = expressionList(node.firstChild(fieldName: "left")).count
            return iteration.prefix(count).map { ReceiverTypeHint(type: $0) }
        }
        if values.count == 1 {
            return goInitializerTypes(values[0], path: path, typeNames: typeNames, bindings: bindings)
        }
        return values.map { value in
            let candidates = goInitializerTypes(value, path: path, typeNames: typeNames, bindings: bindings)
            return candidates.count == 1 ? candidates[0] : ReceiverTypeHint()
        }
    }

    private static func goInitializerTypes(
        _ node: SyntaxNode, path: String, typeNames: MemberTypeNames, bindings: [String: [Binding]]
    ) -> [ReceiverTypeHint] {
        let value = node.kind == "unary_expression" && node.firstChild(fieldName: "operator")?.text == "&"
            ? node.firstChild(fieldName: "operand") ?? node
            : node
        if value.kind == "composite_literal", let type = value.firstChild(fieldName: "type") {
            return [ReceiverTypeHint.read(MemberDeclarations.leaves(of: type).map(\.text), language: .go)]
        }
        if value.kind == "identifier", let binding = visibleBinding(value.text, at: value, in: bindings) {
            return [binding.hint]
        }
        guard value.kind == "call_expression", let callee = value.firstChild(fieldName: "function"),
              callee.kind == "identifier", bindings[callee.text]?.contains(where: {
                  let offset = callee.range.start.utf16Offset
                  return $0.from <= offset && offset < $0.through
              }) != true
        else { return [] }
        return typeNames.goResults(of: callee.text, in: path)
    }

    static func visibleBinding(
        _ name: String, at node: SyntaxNode, in bindings: [String: [Binding]]
    ) -> Binding? {
        let offset = node.range.start.utf16Offset
        return bindings[name]?.last { $0.from <= offset && offset < $0.through }
    }

    static func inferredLiteral(_ node: SyntaxNode?, language: SourceLanguage) -> ReceiverTypeHint {
        guard let node else { return ReceiverTypeHint() }
        let constructor = node.kind == "new_expression" ? node.firstChild(fieldName: "constructor")
            : language == .python && node.kind == "call" ? node.firstChild(fieldName: "function") : nil
        if let constructor, let type = typeName(MemberDeclarations.leaves(of: constructor).map(\.text)),
           type.split(separator: ".").last?.first?.isUppercase == true
        {
            return ReceiverTypeHint(type: type)
        }
        if ["array", "list", "tuple", "set"].contains(node.kind) {
            let children = node.children.filter { $0.isNamed && !$0.kind.hasSuffix("comment") }
            let hints = Set(children.map { inferredLiteral($0, language: language).type })
            return ReceiverTypeHint(iteration: [hints.count == 1 ? hints.first.flatMap(\.self) : nil])
        }
        return ReceiverTypeHint()
    }

    private static func bindNestedCallable(
        _ node: SyntaxNode, language: SourceLanguage, into bindings: inout [String: [Binding]]
    ) -> SyntaxNode? {
        guard let body = node.firstChild(fieldName: "body") else { return nil }
        let range = body.range.utf16Range
        let parameters = node.firstChild(fieldName: "parameters")?.children.filter(\.isNamed)
            ?? node.children.filter { $0.kind == "parameter" }
        for parameter in parameters {
            let annotation = parameter.firstChild(fieldName: "type")
            let hint = annotation.map {
                ReceiverTypeHint.read(MemberDeclarations.leaves(of: $0).map(\.text), language: language)
            } ?? ReceiverTypeHint()
            let names = parameter.children.filter { $0.fieldName == "name" }
            let pattern = parameter.firstChild(fieldName: "pattern") ?? names.first
                ?? parameter.children.first(where: { $0.kind == "identifier" }) ?? parameter
            for name in language == .go ? names : [pattern] {
                if MemberReferences.isIdentifier(name.text) {
                    addBinding(
                        name.text,
                        hint: hint,
                        evidence: annotation == nil ? .known : .annotated,
                        in: range,
                        scopeStart: range.lowerBound,
                        into: &bindings
                    )
                } else if language == .javascript || language == .typescript {
                    bindScriptPattern(name, type: nil, explicitlyTyped: true, in: range, into: &bindings)
                }
            }
        }
        return body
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

    static func goNamedType(_ tokens: [String]) -> String? {
        if let arguments = tokens.firstIndex(of: "["), tokens.last == "]" {
            return typeName(Array(tokens[..<arguments]))
        }
        return typeName(tokens)
    }

    private static func goParameterBindings(of entity: SourceEntity) -> [(String, ReceiverTypeHint)] {
        let types = goParameters(of: entity)
        return (entity.parameterNames ?? []).map { ($0, types[$0] ?? ReceiverTypeHint()) }
    }

    private static func goParameters(of entity: SourceEntity) -> [String: ReceiverTypeHint] {
        guard let header = entity.declarationHeader else { return [:] }
        let names = Set(entity.parameterNames ?? [])
        var result: [String: ReceiverTypeHint] = [:]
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
        _ clause: [String], named names: Set<String>, waiting: inout [String], result: inout [String: ReceiverTypeHint]
    ) {
        guard let name = clause.first, names.contains(name) else { return }
        if clause.count == 1 {
            waiting.append(name)
        } else {
            let hint = ReceiverTypeHint.read(Array(clause.dropFirst()), language: .go)
            for parameter in waiting + [name] where result[parameter] == nil {
                result[parameter] = hint
            }
            waiting.removeAll()
        }
    }

    /// Simple parameter annotations as present in the saved declaration header.
    private static func parameters(of entity: SourceEntity, language: SourceLanguage) -> [(String, ReceiverTypeHint)] {
        guard MemberDeclarations.isCallable(entity.kind), language != .go,
              let header = entity.declarationHeader, let open = parameterStart(in: header)
        else { return [] }
        var depth = 0
        var start = open + 1
        var result: [(String, ReceiverTypeHint)] = []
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
                        let spelling = Array(parameter[(colon + 1)...].prefix { $0 != "=" })
                        result.append((name, ReceiverTypeHint.read(spelling, language: language)))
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

    static func typeName(_ tokens: [String]) -> String? {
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
