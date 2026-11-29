import FlowDeltaCore
import FlowDeltaParse

/// Reads the names a flow node defines and uses from its syntax, using a language's binding rules.
struct SyntaxBindingFacts {
    private let rules: LanguageBindingRules
    private let profile: LanguageProfile
    private let syntaxByID: [StableID: SyntaxNode]
    private let parentByID: [StableID: SyntaxNode]
    /// Names that the function's own `global` or `nonlocal` statements declare non-local. Statements in nested
    /// functions and classes declare names of those scopes.
    let nonLocalNames: Set<String>
    /// The named results a bare `return` reads.
    private let resultNames: Set<String>

    private static let bodyFields: Set<String> = ["body", "consequence", "alternative"]
    private static let clauseKinds: Set<String> = [
        "case_clause", "expression_case", "default_case", "type_case", "communication_case", "elif_clause",
        "else_clause"
    ]
    private static let caseFields: Set<String> = ["value", "communication", "guard", "pattern", "alias"]

    init(entity: SourceEntity, profile: LanguageProfile, rules: LanguageBindingRules) {
        self.rules = rules
        self.profile = profile
        let all = [entity.body] + entity.body.descendants
        syntaxByID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var parents: [StableID: SyntaxNode] = [:]
        for node in all {
            for child in node.children {
                parents[child.id] = node
            }
        }
        parentByID = parents
        var statements: [SyntaxNode] = []
        func collectNonLocal(in node: SyntaxNode) {
            for child in node.children {
                if rules.nonLocalKinds.contains(child.kind) {
                    statements.append(child)
                } else if !rules.nestedDeclarationKinds.contains(child.kind), !rules.scopedKinds.contains(child.kind) {
                    collectNonLocal(in: child)
                }
            }
        }
        collectNonLocal(in: entity.body)
        nonLocalNames = Set(statements.flatMap { statement in
            statement.descendants.filter { rules.identifierKinds.contains($0.kind) }.map(\.text)
        })
        resultNames = Set(entity.resultNames ?? [])
    }

    func facts(for node: FlowNode) -> LexicalFacts {
        guard !node.isSynthetic else { return .empty }
        var walker = BindingWalker(rules: rules)
        for root in node.syntaxIDs.compactMap({ syntaxByID[$0] }) {
            switch node.kind {
            case .condition:
                walkCondition(header(containing: root), with: &walker)
            case .switchCase:
                walkCase(root, with: &walker)
            case .catchBlock:
                for child in root.children where !isBody(child) && child.fieldName != "alias" {
                    walker.walk(child)
                }
                if let alias = root.firstChild(fieldName: "alias") {
                    walker.bind(alias, alsoUse: false)
                }
            case .basicBlock where profile.loopKinds.contains(root.kind):
                // The node after a loop carries the loop's syntax but runs none of it.
                continue
            default:
                walker.walk(root)
                if rules.bareReturnKinds.contains(root.kind), !root.children.contains(where: \.isNamed) {
                    // A bare `return` returns the named results.
                    walker.read(resultNames)
                }
            }
        }
        return lexicalFacts(from: walker)
    }

    private func walkCondition(_ statement: SyntaxNode, with walker: inout BindingWalker) {
        if let loop = loopHeader(statement) {
            if loop.kind == "for_clause", let condition = loop.firstChild(fieldName: "condition") {
                walker.walk(condition)
            }
        } else {
            walker.walkHeader(of: statement) { child in
                isBody(child) || (statement.kind == "type_switch_statement" && child.fieldName == "alias")
            }
        }
    }

    private func walkCase(_ root: SyntaxNode, with walker: inout BindingWalker) {
        if let parent = parentByID[root.id], parent.kind == "type_switch_statement",
           let alias = parent.firstChild(fieldName: "alias")
        {
            walker.bind(alias, alsoUse: false, declaring: true)
        }
        for child in root.children
            where Self.caseFields.contains(child.fieldName ?? "") || child.kind == "case_pattern"
        {
            if child.kind == "case_pattern" {
                walker.walkPattern(child)
            } else if child.kind != "receive_statement" {
                // A Go receive has its own executable node in the case.
                walker.walk(child)
            }
        }
    }

    private func lexicalFacts(from walker: BindingWalker) -> LexicalFacts {
        let ignored = rules.ignoredNames
        let definitionsToIgnore = ignored.union(nonLocalNames)
        return LexicalFacts(
            definitions: walker.definitions.subtracting(definitionsToIgnore),
            uses: walker.freeUses.subtracting(ignored),
            declarations: walker.declarations.subtracting(definitionsToIgnore),
            possibleDefinitions: walker.possibleDefinitions.subtracting(definitionsToIgnore)
        )
    }

    func edgeEffects(for graph: ControlFlowGraph) -> [StableID: EdgeBindingEffects] {
        var loopEffects: [StableID: LoopBindingEffects] = [:]
        var handlers: [StableID: [StableID: Set<String>]] = [:]
        let handlerAnchors = profile.language == .python ? handlerSyntaxAnchors(entity: graph.entityID) : [:]
        for node in graph.nodes {
            let syntax = node.syntaxIDs.first.flatMap { syntaxByID[$0] }
            if node.kind == .condition, let syntax, let loop = loopHeader(header(containing: syntax)) {
                loopEffects[node.id] = effects(for: loop)
            }
            if profile.language == .python, let anchor = syntax ?? handlerAnchors[node.id] {
                let aliases = enclosingHandlerAliases(at: anchor)
                if !aliases.isEmpty {
                    handlers[node.id] = aliases
                }
            }
        }
        var effects: [StableID: EdgeBindingEffects] = [:]
        for edge in graph.edges {
            var effect = EdgeBindingEffects()
            if let loop = loopEffects[edge.source], loop.iterates(on: edge) {
                effect.transfers.append(.init(origin: edge.source, facts: loop.iteration))
            }
            if let loop = loopEffects[edge.target] {
                let isBackEdge = edge.kind == .loopBack || edge.kind == .continueFlow
                effect.transfers.append(.init(origin: edge.target, facts: isBackEdge ? loop.post : loop.initial))
            }
            for (handler, names) in handlers[edge.source, default: [:]] where handlers[edge.target]?[handler] == nil {
                effect.deletions.formUnion(names)
            }
            if !effect.transfers.isEmpty || !effect.deletions.isEmpty {
                effects[edge.id] = effect
            }
        }
        return effects
    }

    private struct LoopBindingEffects {
        let initial: LexicalFacts
        let iteration: LexicalFacts
        let post: LexicalFacts
        let isRange: Bool

        func iterates(on edge: FlowEdge) -> Bool {
            edge.kind == .conditionTrue || (isRange && edge.kind == .loopBack && edge.source == edge.target)
        }
    }

    private func loopHeader(_ statement: SyntaxNode) -> SyntaxNode? {
        guard profile.loopKinds.contains(statement.kind) else { return nil }
        if profile.language == .python, statement.kind == "for_statement" {
            return statement
        }
        return statement.children.first { $0.kind == "for_clause" || $0.kind == "range_clause" }
    }

    private func effects(for loop: SyntaxNode) -> LoopBindingEffects {
        var initial = BindingWalker(rules: rules)
        var iteration = BindingWalker(rules: rules)
        var post = BindingWalker(rules: rules)
        if loop.kind == "for_clause" {
            if let initializer = loop.firstChild(fieldName: "initializer") {
                initial.walk(initializer)
            }
            if let update = loop.firstChild(fieldName: "update") {
                post.walk(update)
            }
        } else {
            for child in loop.children where child.fieldName == "right" {
                initial.walk(child)
            }
            if let target = loop.firstChild(fieldName: "left") {
                let declares = loop.children.contains { !$0.isNamed && $0.text == ":=" }
                iteration.bind(target, alsoUse: false, declaring: declares)
            }
        }
        return LoopBindingEffects(
            initial: lexicalFacts(from: initial),
            iteration: lexicalFacts(from: iteration),
            post: lexicalFacts(from: post),
            isRange: loop.kind == "range_clause"
        )
    }

    private func handlerSyntaxAnchors(entity: StableID) -> [StableID: SyntaxNode] {
        var anchors: [StableID: SyntaxNode] = [:]
        for syntax in syntaxByID.values {
            let roles: [SyntheticFlowRole]
            if profile.tryKinds.contains(syntax.kind) {
                roles = [.tryEntry, .tryExit, .catchDispatch]
            } else if profile.switchKinds.contains(syntax.kind) {
                roles = [.switchExit]
            } else {
                continue
            }
            for role in roles {
                anchors[role.nodeID(entity: entity, syntax: syntax.id)] = syntax
            }
        }
        return anchors
    }

    private func enclosingHandlerAliases(at node: SyntaxNode) -> [StableID: Set<String>] {
        var result: [StableID: Set<String>] = [:]
        var next: SyntaxNode? = node
        while let syntax = next {
            if syntax.kind == "except_clause" || syntax.kind == "except_group_clause" {
                var walker = BindingWalker(rules: rules)
                for child in syntax.children where !isBody(child) {
                    if child.fieldName == "alias" {
                        walker.bind(child, alsoUse: false)
                    } else if child.kind == "as_pattern" {
                        walker.walk(child)
                    }
                }
                if !walker.definitions.isEmpty {
                    result[syntax.id] = walker.definitions
                }
            }
            next = parentByID[syntax.id]
        }
        return result
    }

    /// Where each node's names are declared and which scopes it is inside, for languages whose declarations end
    /// with their block. Without block scopes every name belongs to the function.
    func scopes(for nodes: [FlowNode], function: StableID) -> BindingScopes {
        guard !rules.blockScopeKinds.isEmpty else { return BindingScopes(function: function) }
        var enclosing: [StableID: Set<StableID>] = [:]
        var declaring: [StableID: StableID] = [:]
        var depth: [StableID: Int] = [:]
        for node in nodes where !node.isSynthetic {
            guard let root = node.syntaxIDs.lazy.compactMap({ syntaxByID[$0] }).first else { continue }
            // The node after a loop runs none of the loop, so it is outside the loop's scope.
            let isAfterLoop = node.kind == .basicBlock && profile.loopKinds.contains(root.kind)
            var chain: [SyntaxNode] = []
            var current: SyntaxNode? = isAfterLoop ? parentByID[root.id] : root
            while let syntax = current, syntax.id != function {
                if rules.blockScopeKinds.contains(syntax.kind) {
                    chain.append(syntax)
                }
                current = parentByID[syntax.id]
            }
            enclosing[node.id] = Set(chain.map(\.id))
            for (index, scope) in chain.enumerated() {
                depth[scope.id] = chain.count - index
            }
            let header = node.kind == .condition ? header(containing: root) : nil
            declaring[node.id] = header.flatMap { rules.blockScopeKinds.contains($0.kind) ? $0.id : nil }
                ?? chain.first?.id ?? function
        }
        return BindingScopes(function: function, enclosing: enclosing, declaring: declaring, depth: depth)
    }

    /// The statement whose header holds `syntax`: a condition, loop or switch, or `syntax` itself.
    private func header(containing syntax: SyntaxNode) -> SyntaxNode {
        let headers = profile.conditionKinds.union(profile.loopKinds).union(profile.switchKinds)
        if headers.contains(syntax.kind) {
            return syntax
        }
        if let parent = parentByID[syntax.id], headers.contains(parent.kind) {
            return parent
        }
        return syntax
    }

    private func isBody(_ child: SyntaxNode) -> Bool {
        Self.bodyFields.contains(child.fieldName ?? "")
            || profile.statementContainers.contains(child.kind)
            || Self.clauseKinds.contains(child.kind)
    }
}

/// Collects definitions and uses from syntax by a language's binding rules.
struct BindingWalker {
    let rules: LanguageBindingRules
    private(set) var definitions: Set<String> = []
    private(set) var possibleDefinitions: Set<String> = []
    /// Uses that come before any definition of their name in evaluation order, which a closure captures.
    private(set) var freeUses: Set<String> = []
    /// Definitions that declare a new name in the innermost scope, such as Go's `x := 1` and `var x int`, rather
    /// than assign an existing one.
    private(set) var declarations: Set<String> = []

    mutating func walk(_ node: SyntaxNode) {
        let kind = node.kind
        if rules.identifierKinds.contains(kind) {
            use(node.text)
        } else if kind == "comment" || rules.nonLocalKinds.contains(kind) {
            return
        } else if kind == "conditional_expression" {
            walkConditionalExpression(node)
        } else if rules.scopedKinds.contains(kind) {
            walkScoped(node)
        } else if kind == "import_statement" || kind == "import_from_statement" {
            walkImport(node)
        } else if rules.blockScopeKinds.contains(kind) {
            walkBlock(node)
        } else if let field = rules.targetFields[kind] {
            walkAssignment(node, targetField: field)
        } else if let keyTypes = rules.evaluatedKeyLiterals[kind],
                  let type = node.firstChild(fieldName: "type"), keyTypes.contains(type.kind)
        {
            if let body = node.firstChild(fieldName: "body") {
                walkLiteralValue(body, type: type)
            }
        } else {
            walkDeclarationOrChildren(node)
        }
    }

    mutating func read(_ names: Set<String>) {
        for name in names.sorted() {
            use(name)
        }
    }

    private mutating func use(_ name: String) {
        if !definitions.contains(name) {
            freeUses.insert(name)
        }
    }

    private mutating func define(_ name: String, declaring: Bool = false) {
        definitions.insert(name)
        possibleDefinitions.remove(name)
        if declaring {
            declarations.insert(name)
        }
    }

    private mutating func walkConditionalExpression(_ node: SyntaxNode) {
        let expressions = node.children.filter { $0.isNamed && $0.kind != "comment" }
        guard expressions.count == 3 else {
            walkChildren(of: node)
            return
        }
        // Python's grammar stores the result before the condition, but evaluates the condition first.
        walk(expressions[1])
        var alternative = self
        walk(expressions[0])
        alternative.walk(expressions[2])

        let definite = definitions.intersection(alternative.definitions)
        possibleDefinitions.formUnion(alternative.possibleDefinitions)
        possibleDefinitions.formUnion(definitions.union(alternative.definitions))
        possibleDefinitions.subtract(definite)
        definitions = definite
        freeUses.formUnion(alternative.freeUses)
    }

    /// Declarations, aliases, member accesses and keyed elements, or else every child.
    private mutating func walkDeclarationOrChildren(_ node: SyntaxNode) {
        let kind = node.kind
        if rules.nestedDeclarationKinds.contains(kind) {
            walkDefinitionTime(node)
            let declaration = node.firstChild(fieldName: "definition") ?? node
            if declaration.kind == "class_definition", let body = declaration.firstChild(fieldName: "body") {
                var suite = BindingWalker(rules: rules)
                suite.walk(body)
                read(suite.freeUses)
            }
            if let name = declaration.firstChild(fieldName: "name"), rules.identifierKinds.contains(name.kind) {
                define(name.text)
            }
        } else if rules.declarationKinds.contains(kind) {
            for child in node.children where !isType(child) && child.fieldName != "name" {
                walk(child)
            }
            for child in node.children where child.fieldName == "name" && rules.identifierKinds.contains(child.kind) {
                define(child.text, declaring: true)
            }
        } else if rules.aliasKinds.contains(kind) {
            bind(node, alsoUse: false)
        } else if let member = rules.memberFields[kind] {
            for child in node.children where child.fieldName != member {
                walk(child)
            }
        } else if rules.keyedKinds.contains(kind) {
            walkKeyed(node)
        } else {
            walkChildren(of: node)
        }
    }

    private mutating func walkBlock(_ node: SyntaxNode) {
        let enclosingDefinitions = definitions
        let enclosingDeclarations = declarations
        declarations = []
        walkChildren(of: node)
        definitions.subtract(declarations.subtracting(enclosingDefinitions))
        declarations = enclosingDeclarations
    }

    private mutating func walkImport(_ node: SyntaxNode) {
        for name in node.children where name.fieldName == "name" {
            if let alias = name.firstChild(fieldName: "alias") {
                define(alias.text)
            } else if let first = name.children.first(where: { rules.identifierKinds.contains($0.kind) }) {
                define(first.text)
            }
        }
    }

    mutating func walkPattern(_ node: SyntaxNode) {
        switch node.kind {
        case "dotted_name":
            let names = node.children.filter { rules.identifierKinds.contains($0.kind) }
            if names.count == 1, let name = names.first, name.text != "_" {
                define(name.text)
            } else if let first = names.first {
                use(first.text)
            }
        case "splat_pattern", "as_pattern":
            for child in node.children where child.isNamed {
                if rules.identifierKinds.contains(child.kind), child.text != "_" {
                    define(child.text)
                } else {
                    walkPattern(child)
                }
            }
        case "class_pattern", "keyword_pattern":
            let named = node.children.filter(\.isNamed)
            if node.kind == "class_pattern", let head = named.first {
                walk(head)
            }
            for child in named.dropFirst() {
                walkPattern(child)
            }
        default:
            for child in node.children where child.isNamed {
                if child.fieldName == "key" {
                    walk(child)
                } else {
                    walkPattern(child)
                }
            }
        }
    }

    /// Reads what a nested declaration evaluates when it is declared: its decorators, default values and base
    /// classes. Its body, names and annotations are not read.
    private mutating func walkDefinitionTime(_ node: SyntaxNode) {
        for child in node.children where child.fieldName != "body" && !isType(child) {
            if rules.definitionTimeKinds.contains(child.kind) || rules.definitionTimeFields
                .contains(child.fieldName ?? "")
            {
                walk(child)
            } else if !rules.identifierKinds.contains(child.kind) {
                walkDefinitionTime(child)
            }
        }
    }

    /// Walks children, binding an identifier that follows an `as` token (`except E as e`, `import a as b`).
    private mutating func walkChildren(of node: SyntaxNode) {
        var afterAs = false
        for child in node.children where !isType(child) {
            if afterAs, rules.identifierKinds.contains(child.kind) {
                define(child.text)
            } else {
                walk(child)
            }
            afterAs = !child.isNamed && child.text == "as"
        }
    }

    /// Walks a condition, loop or switch header: its binding rules apply, but its bodies are separate nodes.
    mutating func walkHeader(of statement: SyntaxNode, skipping isBody: (SyntaxNode) -> Bool) {
        if let field = rules.targetFields[statement.kind] {
            walkAssignment(statement, targetField: field, skipping: isBody)
        } else {
            for child in statement.children where !isBody(child) && !isType(child) {
                walk(child)
            }
        }
    }

    private mutating func walkAssignment(
        _ node: SyntaxNode,
        targetField field: String,
        skipping isSkipped: (SyntaxNode) -> Bool = { _ in false }
    ) {
        if let valueField = rules.valueFields[node.kind], node.firstChild(fieldName: valueField) == nil {
            // An annotation without a value, such as `x: int`, writes nothing.
            return
        }
        let target = field.isEmpty ? node.children.first(where: \.isNamed) : node.firstChild(fieldName: field)
        let operatorText = node.firstChild(fieldName: "operator")?.text
            ?? node.children.first { !$0.isNamed && $0.text.hasSuffix("=") }?.text
        let compound = rules.compoundKinds.contains(node.kind)
            || (rules.operatorAssignmentKinds.contains(node.kind) && operatorText != "=" && operatorText != ":=")
        // The value is evaluated before the target is written, so `x := x + 1` reads the previous `x`.
        for child in node.children where !isType(child) && !isSkipped(child) && child.id != target?.id {
            walk(child)
        }
        if let target, !isType(target), !isSkipped(target) {
            bind(target, alsoUse: compound, declaring: operatorText.map(rules.declaringOperators.contains) ?? false)
        }
    }

    /// Binds the identifiers a target names; member and index targets only read their operands.
    mutating func bind(_ target: SyntaxNode, alsoUse: Bool, declaring: Bool = false) {
        if rules.identifierKinds.contains(target.kind) {
            if alsoUse {
                use(target.text)
            }
            define(target.text, declaring: declaring)
        } else if rules.targetGroupKinds.contains(target.kind) || rules.aliasKinds.contains(target.kind) {
            for child in target.children where child.isNamed {
                bind(child, alsoUse: alsoUse, declaring: declaring)
            }
        } else {
            walk(target)
        }
    }

    /// A keyword argument's or struct field's key is a name, not a variable; its value is read.
    private mutating func walkKeyed(_ node: SyntaxNode) {
        let named = node.children.filter(\.isNamed)
        for (index, child) in named.enumerated() {
            let isKey = child.fieldName == "name" || (index == 0 && named.count > 1 && isBareIdentifier(child))
            if !isKey {
                walk(child)
            }
        }
    }

    private func isBareIdentifier(_ node: SyntaxNode) -> Bool {
        if rules.identifierKinds.contains(node.kind) {
            return true
        }
        let named = node.children.filter(\.isNamed)
        return named.count == 1 && isBareIdentifier(named[0])
    }

    /// A map literal's keys and an array or slice literal's index keys are values it reads, unlike a struct
    /// literal's field labels.
    private mutating func walkLiteralValue(_ node: SyntaxNode, type: SyntaxNode) {
        let elementType = type.firstChild(fieldName: "value") ?? type.firstChild(fieldName: "element")
        let evaluatedKeys = rules.evaluatedKeyLiterals["composite_literal", default: []].contains(type.kind)
        for element in node.children where element.isNamed {
            if let key = element.firstChild(fieldName: "key"), evaluatedKeys {
                walk(key)
            }
            let value = element.firstChild(fieldName: "value") ?? element
            if let nested = value.children.first(where: { $0.kind == "literal_value" }), let elementType {
                walkLiteralValue(nested, type: elementType)
            } else {
                walk(value)
            }
        }
    }

    /// A lambda, comprehension or function literal reads outer names but keeps the names it binds.
    private mutating func walkScoped(_ node: SyntaxNode) {
        if node.children.contains(where: { rules.comprehensionClauseKinds.contains($0.kind) }) {
            walkComprehension(node)
            return
        }
        var inner = BindingWalker(rules: rules)
        var bound: Set<String> = []
        for child in node.children where !isType(child) {
            guard rules.scopedBindingFields.contains(child.fieldName ?? "") else {
                inner.walk(child)
                continue
            }
            let parameters = rules.identifierKinds.contains(child.kind) ? [child] : child.children.filter(\.isNamed)
            for parameter in parameters {
                bound.formUnion(rules.declaredNames(ofParameter: parameter))
                // Default values are evaluated where the lambda or literal is created.
                for value in parameter.children where value.fieldName == "value" {
                    walk(value)
                }
            }
        }
        read(inner.freeUses.subtracting(bound))
    }

    /// A comprehension's loop targets stay inside it. Its first iterable is evaluated in the enclosing scope, and an
    /// assignment expression inside it binds in the enclosing scope (PEP 572).
    private mutating func walkComprehension(_ node: SyntaxNode) {
        var inner = BindingWalker(rules: rules)
        var targets: Set<String> = []
        var isFirstClause = true
        for child in node.children where child.isNamed && child.fieldName != "body" && !isType(child) {
            guard rules.comprehensionClauseKinds.contains(child.kind) else {
                inner.walk(child)
                continue
            }
            let field = rules.targetFields[child.kind] ?? "left"
            for part in child.children where part.fieldName != field && !isType(part) {
                if isFirstClause, part.fieldName == "right" {
                    walk(part)
                } else {
                    inner.walk(part)
                }
            }
            if let target = child.firstChild(fieldName: field) {
                var bindings = BindingWalker(rules: rules)
                bindings.bind(target, alsoUse: false)
                targets.formUnion(bindings.definitions)
                for name in bindings.definitions {
                    inner.define(name)
                }
            }
            isFirstClause = false
        }
        if let body = node.firstChild(fieldName: "body") {
            inner.walk(body)
        }
        read(inner.freeUses.subtracting(targets))
        if node.kind != "generator_expression" {
            let possible = inner.definitions.union(inner.possibleDefinitions).subtracting(targets)
            possibleDefinitions.formUnion(possible.subtracting(definitions))
        }
    }

    private func isType(_ node: SyntaxNode) -> Bool {
        rules.typeFields.contains(node.fieldName ?? "")
    }
}
