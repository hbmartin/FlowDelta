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
    /// The fields a case node reads. A Go `select` case's send or receive (`communication`) is a node of its own.
    private static let caseFields: Set<String> = ["value", "guard", "pattern", "alias"]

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
        guard node.hasDataFacts else { return .empty }
        var walker = BindingWalker(rules: rules)
        for root in factRoots(of: node) {
            switch node.kind {
            case .condition:
                walkCondition(root, with: &walker)
            case .switchCase:
                walkCase(root, with: &walker)
            case .catchBlock:
                for child in root.children where !isBody(child) && child.fieldName != "alias" {
                    if profile.language == .python, child.kind == "as_pattern" {
                        for value in child.children where value.fieldName != "alias" {
                            walker.walk(value)
                        }
                        continue
                    }
                    walker.walk(child)
                }
                if let alias = handlerAlias(in: root) {
                    walker.bind(alias, alsoUse: false)
                }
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

    /// The syntax a node's facts are read from, once each: the construct whose header a decision, case or catch node
    /// lists, and any other node's own syntax.
    private func factRoots(of node: FlowNode) -> [SyntaxNode] {
        var seen: Set<StableID> = []
        let roots = FlowHeaderSyntax.outermost(node.syntaxIDs, syntaxByID: syntaxByID, parentByID: parentByID)
        return roots.compactMap { root -> SyntaxNode? in
            if profile.language == .rust, node.kind == .switchCase,
               let pattern = parentByID[root.id], pattern.kind == "match_pattern", let arm = parentByID[pattern.id]
            {
                return seen.insert(arm.id).inserted ? arm : nil
            }
            let construct: SyntaxNode = switch node.kind {
            case .condition:
                header(containing: root)
            case .switchCase, .catchBlock:
                root.flowCaseHeader != nil || root.kind == "switch_entry" || profile.catchKinds.contains(root.kind)
                    ? root : parentByID[root.id] ?? root
            default:
                root
            }
            return seen.insert(construct.id).inserted ? construct : nil
        }
    }

    private func walkCondition(_ statement: SyntaxNode, with walker: inout BindingWalker) {
        if profile.language == .rust, let binding = rustConditionalBinding(in: statement) {
            if let value = binding.firstChild(fieldName: "value") {
                walker.walk(value)
            }
            if let pattern = binding.firstChild(fieldName: "pattern") {
                var names = BindingWalker(rules: rules)
                names.bind(pattern, alsoUse: false, declaring: true, rustPattern: true)
                walker.read(names.freeUses)
            }
        } else if profile.language == .rust, let parent = parentByID[statement.id],
                  parent.kind == "let_chain" || parent.kind == "match_pattern"
        {
            walker.walk(statement)
        } else if profile.language == .python, statement.kind == "conditional_expression" {
            walker.walk(statement)
        } else if let loop = loopHeader(statement) {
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
        if root.kind == "match_arm" {
            walker.read(rustArmBindings(root).freeUses)
            return
        }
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
            } else {
                walker.walk(child)
            }
        }
    }

    /// A Rust match arm declares what its pattern binds, then reads its guard; its value is a node of its own.
    private func rustArmBindings(_ arm: SyntaxNode) -> BindingWalker {
        var walker = BindingWalker(rules: rules)
        guard let pattern = arm.firstChild(fieldName: "pattern") else { return walker }
        for child in pattern.children where child.isNamed && child.fieldName != "condition" {
            walker.bind(child, alsoUse: false, declaring: true, rustPattern: true)
        }
        return walker
    }

    private func rustConditionalBinding(in syntax: SyntaxNode) -> SyntaxNode? {
        if syntax.kind == "let_condition" || syntax.kind == "let_declaration" {
            return syntax
        }
        return syntax.firstChild(fieldName: "condition").flatMap { $0.kind == "let_condition" ? $0 : nil }
    }

    private func rustSuccessFacts(for node: FlowNode) -> LexicalFacts? {
        let roots = factRoots(of: node)
        let names: BindingWalker
        if node.kind == .switchCase, let arm = roots.first(where: { $0.kind == "match_arm" }) {
            names = rustArmBindings(arm)
        } else if node.kind == .condition, let binding = roots.lazy.compactMap(rustConditionalBinding).first,
                  let pattern = binding.firstChild(fieldName: "pattern")
        {
            var walker = BindingWalker(rules: rules)
            walker.bind(pattern, alsoUse: false, declaring: true, rustPattern: true)
            names = walker
        } else {
            return nil
        }
        return LexicalFacts(definitions: names.definitions, uses: [], declarations: names.declarations)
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
        var rustSuccess: [StableID: LexicalFacts] = [:]
        for node in graph.nodes {
            let syntax = node.syntaxIDs.first.flatMap { syntaxByID[$0] }
            if profile.language == .rust, let facts = rustSuccessFacts(for: node) {
                rustSuccess[node.id] = facts
            }
            if node.kind == .condition, let syntax, let loop = loopHeader(header(containing: syntax)) {
                loopEffects[node.id] = effects(for: loop)
            }
            if profile.language == .python, let anchor = syntax ?? handlerAnchor(of: node) {
                let aliases = enclosingHandlerAliases(at: anchor)
                if !aliases.isEmpty {
                    handlers[node.id] = aliases
                }
            }
        }
        var effects: [StableID: EdgeBindingEffects] = [:]
        for edge in graph.edges {
            var effect = EdgeBindingEffects()
            if edge.kind == .conditionTrue, let facts = rustSuccess[edge.source] {
                effect.transfers.append(.init(origin: edge.source, facts: facts))
            }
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
        if profile.language == .python && statement.kind == "for_statement"
            || profile.language == .rust && statement.kind == "for_expression"
        {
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
        } else if loop.kind == "for_expression" {
            // Rust's `for pattern in value` declares the pattern's names in each iteration.
            if let value = loop.firstChild(fieldName: "value") {
                initial.walk(value)
            }
            if let pattern = loop.firstChild(fieldName: "pattern") {
                iteration.bind(pattern, alsoUse: false, declaring: true)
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

    /// Where a synthesized node sits among exception handlers: at its owner, except that the gate after an `except*`
    /// clause is outside that clause's handler.
    private func handlerAnchor(of node: FlowNode) -> SyntaxNode? {
        guard let synthesis = node.synthesis, let owner = syntaxByID[synthesis.ownerSyntaxID] else { return nil }
        return synthesis.role == FlowNodeSynthesis.exceptionGroupGate ? parentByID[owner.id] : owner
    }

    private func enclosingHandlerAliases(at node: SyntaxNode) -> [StableID: Set<String>] {
        var result: [StableID: Set<String>] = [:]
        var next: SyntaxNode? = node
        while let syntax = next {
            if profile.catchKinds.contains(syntax.kind), let alias = handlerAlias(in: syntax) {
                var walker = BindingWalker(rules: rules)
                walker.bind(alias, alsoUse: false)
                if !walker.definitions.isEmpty {
                    result[syntax.id] = walker.definitions
                }
            }
            next = parentByID[syntax.id]
        }
        return result
    }

    private func handlerAlias(in syntax: SyntaxNode) -> SyntaxNode? {
        syntax.firstChild(fieldName: "alias") ??
            (profile.language == .python
                ? syntax.children.first { $0.kind == "as_pattern" }?.firstChild(fieldName: "alias")
                : nil)
    }

    /// Where each node's names are declared and which scopes it is inside, for languages whose declarations end
    /// with their block. Without block scopes every name belongs to the function.
    func scopes(for nodes: [FlowNode], function: StableID) -> BindingScopes {
        guard !rules.blockScopeKinds.isEmpty else { return BindingScopes(function: function) }
        var enclosing: [StableID: Set<StableID>] = [:]
        var declaring: [StableID: StableID] = [:]
        var depth: [StableID: Int] = [:]
        for node in nodes where node.hasDataFacts {
            guard let root = node.syntaxIDs.lazy.compactMap({ syntaxByID[$0] }).first else { continue }
            var chain: [SyntaxNode] = []
            var current: SyntaxNode? = root
            while let syntax = current, syntax.id != function {
                if rules.blockScopeKinds.contains(syntax.kind) {
                    chain.append(syntax)
                }
                current = parentByID[syntax.id]
            }
            enclosing[node.id] = Set(chain.filter { syntax in
                guard profile.language == .rust else { return true }
                if syntax.kind == "if_expression", let alternative = syntax.firstChild(fieldName: "alternative") {
                    return !alternative.range.contains(utf16Offset: root.range.start.utf16Offset)
                }
                if syntax.kind == "while_expression", let condition = syntax.firstChild(fieldName: "condition") {
                    return root.id != syntax.id && root.id != condition.id
                        && (condition.kind != "let_chain" || condition.children.first(where: \.isNamed)?.id != root.id)
                }
                return true
            }.map(\.id))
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
        if profile.language == .rust, let parent = parentByID[syntax.id], parent.kind == "let_declaration",
           parent.firstChild(fieldName: "alternative") != nil
        {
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
