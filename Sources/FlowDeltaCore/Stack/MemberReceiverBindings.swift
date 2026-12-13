/// Local receiver annotations and where they are visible. Bindings without a usable type still shadow outer ones.
package struct MemberReceiverBindings: Sendable {
    enum Evidence: Sendable {
        case annotated, known, variable, weak
    }

    indirect enum PythonImportBinding: Hashable, Sendable {
        case symbol(module: String, member: String)
        case namespace(String)
        case package(Set<String>)
        case alternatives(Set<Self>)

        func joining(_ other: Self) -> Self {
            if self == other {
                return self
            }
            func candidates(_ value: Self) -> Set<Self> {
                if case let .alternatives(values) = value {
                    return values
                }
                return [value]
            }
            return .alternatives(candidates(self).union(candidates(other)))
        }
    }

    private let byName: [String: [Binding]]

    package init(
        entity: SourceEntity,
        language: SourceLanguage,
        typeNames: MemberTypeNames,
        goImports: Set<String> = [],
        entities: [SourceEntity] = [],
        scriptFileNames: Set<String> = [],
        simpleScriptConstructors: [String: Int] = [:],
        pythonCaptured: PythonCapturedBindings = PythonCapturedBindings(),
        pythonNamespace: PythonReceiverNamespace = PythonReceiverNamespace()
    ) {
        let body = entity.body
        let start = body.range.start.utf16Offset
        let end = body.range.end.utf16Offset
        var result: [String: [Binding]] = [:]
        if language == .python {
            byName = Self.pythonFlow(of: entity, captured: pythonCaptured.states, namespace: pythonNamespace).bindings
            return
        }
        if MemberFamily(language) == .script {
            byName = Self.scriptFlow(
                of: entity,
                language: language,
                in: entities,
                fileNames: scriptFileNames,
                simpleConstructors: simpleScriptConstructors
            ).bindings
            return
        }
        let parameters = language == .go ? Self.goParameterBindings(of: entity)
            : Self.parameters(of: entity, language: language)
        for (name, hint) in parameters {
            result[language == .rust ? RustModules.identifier(name) : name, default: []].append(Binding(
                hint: hint,
                evidence: .annotated,
                from: start,
                through: end,
                scopeStart: language == .go ? start : nil
            ))
        }
        Self.collect(
            in: body,
            language: language,
            path: entity.path,
            typeNames: typeNames,
            goImports: goImports,
            bindings: &result
        )
        byName = result
    }
}

extension MemberReceiverBindings {
    static func scriptFlow(
        of entity: SourceEntity,
        language: SourceLanguage,
        in entities: [SourceEntity] = [],
        fileNames: Set<String> = [],
        simpleConstructors: [String: Int] = [:]
    ) -> ScriptReceiverFlow {
        // Run the enclosing lexical body when it declares a local class, which this entity can then see.
        let classes = entities.filter { $0.kind == .type && $0.body.kind == "class_body" && $0.path == entity.path }
        let owner = classes.isEmpty ? entity : entities.filter { outer in
            outer.id != entity.id && outer.path == entity.path && MemberDeclarations.isCallable(outer.kind)
                && outer.body.range.start <= entity.range.start && entity.range.end <= outer.body.range.end
                && classes.contains {
                    outer.body.range.start <= $0.range.start && $0.range.end <= outer.body.range.end
                }
        }.max { $0.range.utf16Range.count < $1.range.utf16Range.count } ?? entity
        let annotations = parameters(of: owner, language: language)
        // The entity's own parameters then bind as they would in its own flow.
        let focus = owner.id != entity.id && MemberDeclarations.isCallable(entity.kind)
            ? entity.body.range.utf16Range : nil
        var flow = ScriptReceiverFlow(
            entity: owner,
            language: language,
            annotations: annotations,
            fileNames: fileNames,
            simpleConstructors: simpleConstructors,
            focus: focus
        )
        flow.collect(in: owner.body)
        return flow
    }

    package func contains(_ name: String, at offset: Int) -> Bool {
        binding(named: name, at: offset) != nil
    }

    func binding(named name: String, at offset: Int) -> Binding? {
        guard let matches = byName[name] else { return nil }
        if matches.last?.scriptScope != nil {
            return Self.lexicalBinding(in: matches, at: offset)
        }
        return matches.last { $0.from <= offset && offset < $0.through }
    }

    private static func collect(
        in body: SyntaxNode,
        language: SourceLanguage,
        path: String,
        typeNames: MemberTypeNames,
        goImports: Set<String>,
        bindings: inout [String: [Binding]]
    ) {
        let bodyScope = body.range.start.utf16Offset ..< body.range.end.utf16Offset
        var pending: [(SyntaxNode, Range<Int>, SyntaxNode?, Int?)] = body.children.reversed().map { (
            $0,
            bodyScope,
            nil,
            nil
        ) }
        while let (node, enclosingScope, switchAlias, rustSuccessEnd) = pending.popLast() {
            if functions.contains(node.kind) {
                if let nested = bindNestedCallable(node, language: language, into: &bindings) {
                    let range = nested.range.utf16Range
                    pending.append(contentsOf: nested.children.reversed().map { ($0, range, nil, nil) })
                }
                continue
            }
            let scope = scopes.contains(node.kind)
                ? node.range.start.utf16Offset ..< node.range.end.utf16Offset : enclosingScope
            let start = node.range.end.utf16Offset
            let range = start ..< max(start, scope.upperBound)
            if language == .swift, let name = swiftLocalName(in: node) {
                let annotation = node.children.first { $0.kind == "type_annotation" }
                let hint = annotation.map {
                    ReceiverTypeHint.read(MemberDeclarations.leaves(of: $0).map(\.text), language: .swift)
                } ?? ReceiverTypeHint()
                let shadows = visibleBinding(name, at: node, in: bindings) != nil
                addBinding(
                    name,
                    hint: hint,
                    evidence: annotation != nil ? .annotated : shadows ? .known : .variable,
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
                    imports: goImports,
                    into: &bindings
                )
            case .swift:
                collectSwift(node, through: enclosingScope.upperBound, into: &bindings)
            case .rust:
                collectRust(node, in: range, successEnd: rustSuccessEnd, typeNames: typeNames, into: &bindings)
            case .typescript, .javascript, .python:
                break
            }
            let alias = language == .go && node.kind == "type_switch_statement"
                ? node.firstChild(fieldName: "alias") : nil
            let rustBranches = language == .rust && ["if_expression", "while_expression", "match_pattern"]
                .contains(node.kind)
            let successEnd = rustBranches
                ? (node.firstChild(fieldName: "consequence") ?? node.firstChild(fieldName: "body") ?? node).range.end
                .utf16Offset
                : rustSuccessEnd
            pending.append(contentsOf: node.children.reversed().map { child in
                (child, scope, alias, !rustBranches || child.fieldName == "condition" ? successEnd : nil)
            })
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
        scriptScope: Range<Int>? = nil,
        scriptClassDeclaration: ScriptLocalClassID? = nil,
        scriptCallback: ScriptCallbackValue = ScriptCallbackValue(),
        pythonImport: PythonImportBinding? = nil,
        pythonClassObject: String? = nil,
        pythonModuleClass: PythonModuleClass? = nil,
        pythonCallResult: ReceiverTypeHint? = nil,
        pythonCallableEffects: PythonCallableEffects? = nil,
        pythonDeferredCall: PythonDeferredCall? = nil,
        into bindings: inout [String: [Binding]]
    ) {
        guard !range.isEmpty, name != "_",
              MemberReferences.isIdentifier(name) || scriptScope != nil && ScriptReceiverFlow
              .isIteratorBindingName(name)
        else { return }
        bindings[name, default: []].append(Binding(
            hint: hint,
            evidence: evidence,
            from: range.lowerBound,
            through: range.upperBound,
            scopeStart: scopeStart,
            scriptScope: scriptScope,
            scriptClassDeclaration: scriptClassDeclaration,
            scriptCallback: scriptCallback,
            pythonImport: pythonImport,
            pythonClassObject: pythonClassObject,
            pythonModuleClass: pythonModuleClass,
            pythonCallResult: pythonCallResult,
            pythonCallableEffects: pythonCallableEffects,
            pythonDeferredCall: pythonDeferredCall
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
        imports: Set<String>,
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
        let importedCalls = values.map { value in
            Self.isGoImportedCall(value, imports: imports, bindings: bindings)
        }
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
            let imported = importedCalls.count == 1 ? importedCalls[0]
                : importedCalls.indices.contains(index) && importedCalls[index]
            addBinding(
                name.text,
                hint: hint,
                evidence: former == nil && declared == nil && hint.iteration == nil && !imported ? .weak : .known,
                in: range,
                scopeStart: scopeStart,
                into: &bindings
            )
        }
    }

    /// An unknown result from another package supplies no same-package method hint.
    private static func isGoImportedCall(
        _ expression: SyntaxNode, imports: Set<String>, bindings: [String: [Binding]]
    ) -> Bool {
        var node = expression
        while node.kind == "parenthesized_expression", let nested = node.children.first(where: \.isNamed) {
            node = nested
        }
        guard node.kind == "call_expression", var function = node.firstChild(fieldName: "function") else {
            return false
        }
        if function.kind == "index_expression", let operand = function.firstChild(fieldName: "operand") {
            function = operand
        }
        guard function.kind == "selector_expression", let operand = function.firstChild(fieldName: "operand"),
              operand.kind == "identifier", imports.contains(operand.text)
        else { return false }
        return visibleBinding(operand.text, at: operand, in: bindings) == nil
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
            for name in language == .go ? names : [pattern] where MemberReferences.isIdentifier(name.text) {
                addBinding(
                    name.text,
                    hint: hint,
                    evidence: annotation == nil ? .known : .annotated,
                    in: range,
                    scopeStart: range.lowerBound,
                    into: &bindings
                )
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

    private static let functions: Set<String> = [
        "closure_expression", "func_literal", "function_declaration", "function_definition", "function_item",
        "lambda", "method_definition"
    ]
    private static let scopes: Set<String> = [
        "block", "communication_case", "default_case", "expression_case", "expression_switch_statement",
        "for_expression", "for_statement", "if_expression", "if_statement", "match_arm", "select_statement",
        "statement_block", "statements", "type_case", "type_switch_statement", "while_expression", "while_statement"
    ]
}

extension MemberReceiverBindings {
    static func pythonFlow(
        of entity: SourceEntity,
        captured: PythonReceiverFlow.Bindings,
        namespace: PythonReceiverNamespace = PythonReceiverNamespace()
    ) -> PythonReceiverFlow {
        PythonReceiverFlow(
            entity: entity,
            annotations: parameters(of: entity, language: .python),
            captured: captured,
            namespace: namespace
        )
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

    private static func swiftLocalName(in node: SyntaxNode) -> String? {
        guard node.kind == "property_declaration" else { return nil }
        let name = node.firstChild(fieldName: "name")?.firstDescendant(kind: "simple_identifier")
        return name.map { MemberReferences.identifier($0.text) }
    }
}

extension MemberReceiverBindings {
    static func lexicalBinding(
        in candidates: [Binding], at offset: Int, in scope: Range<Int>? = nil, excluding excluded: Range<Int>? = nil
    ) -> Binding? {
        var best: Binding?
        for candidate in candidates.reversed() {
            guard candidate.from <= offset, offset < candidate.through,
                  let lexical = candidate.scriptScope, excluded != lexical, scope == nil || scope == lexical
            else { continue }
            if scope != nil {
                return candidate
            }
            if best?.scriptScope.map({ $0.count > lexical.count }) ?? true {
                best = candidate
            }
        }
        return best
    }
}
