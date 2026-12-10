extension PythonReceiverFlow {
    struct IterableSnapshot: Hashable, Sendable {
        let pending: PythonDeferredCall?
        let element: String?
    }

    struct DeferredComprehension: Hashable, Sendable {
        let node: SyntaxNode
        let owner: Range<Int>
        let path: String
        let kind: PythonExecutionKind
        let first: IterableSnapshot
        let inputs: Set<String>
        let possible: Set<String>

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.node.id == rhs.node.id && lhs.owner == rhs.owner && lhs.path == rhs.path
                && lhs.first == rhs.first && lhs.possible == rhs.possible
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(node.id)
            hasher.combine(owner)
            hasher.combine(path)
            hasher.combine(first)
            hasher.combine(possible)
        }
    }

    struct ComprehensionInput: Hashable {
        let recipe: DeferredComprehension
        let values: Bindings
    }

    private static func generatorKind(of body: SyntaxNode, clauses: [SyntaxNode], firstIterable: SyntaxNode?)
        -> PythonExecutionKind
    {
        var pending = [body] + clauses
        while let part = pending.popLast() {
            if part.id == firstIterable?.id {
                continue
            }
            if part.kind == "generator_expression" {
                // Its first iterable runs in this scope. Its body and later clauses run on advancement.
                if let iterable = outermostIterable(in: part.children) {
                    pending.append(iterable)
                }
                continue
            }
            if part.kind == "await" || part.kind == "for_in_clause" && part.children.contains(where: {
                $0.kind == "async"
            }) {
                return .asyncGenerator
            }
            let declaration = PythonEvaluatedExpressions.declaration(in: part)
            if ["lambda", "function_definition", "class_definition"].contains(declaration.kind) {
                pending.append(contentsOf: PythonEvaluatedExpressions.beforeBody(of: part))
            } else {
                pending.append(contentsOf: part.children.filter(\.isNamed))
            }
        }
        return .generator
    }

    private static func outermostIterable(in children: [SyntaxNode]) -> SyntaxNode? {
        children.first { $0.kind == "for_in_clause" }?.firstChild(fieldName: "right")
    }

    mutating func visitComprehension(_ node: SyntaxNode, in region: Region, state: inout Bindings) {
        deferredResults[node.id] = nil
        guard let body = node.firstChild(fieldName: "body") else { return }
        let clauses = node.children.filter { $0.id != body.id && $0.isNamed }
        let firstIterable = Self.outermostIterable(in: clauses)
        // Even generator creation evaluates its outermost iterable in the enclosing frame.
        if let firstIterable, !visit(firstIterable, in: region, state: &state) {
            return
        }
        let bounds = node.range.utf16Range
        let first = IterableSnapshot(
            pending: firstIterable.flatMap { deferredCall(of: $0, in: state) },
            element: firstIterable.flatMap { valueHint($0).iteration?.first.flatMap(\.self) }
        )
        let effects = comprehensionEffects(
            body: body, clauses: clauses, first: first, scope: bounds, enclosing: state, owner: region.scope
        )
        // Walrus targets bind in this scope, and a generator can run them at any later point.
        let walrus = Dictionary(uniqueKeysWithValues: Self.lexicalNames(in: node).writes.map { ($0, State.unknown) })
        if node.kind == "generator_expression" {
            let kind = Self.generatorKind(of: body, clauses: clauses, firstIterable: firstIterable)
            if let deferred = deferredComprehension(node, kind: kind, first: first, in: region, effects: effects) {
                deferredResults[node.id] = PythonDeferredCall(
                    writes: [kind: []],
                    result: nil,
                    comprehensions: [deferred]
                )
            } else if !effects.isEmpty {
                deferredResults[node.id] = PythonDeferredCall(writes: [kind: effects], result: nil)
            }
            apply(walrus, from: bounds.upperBound, in: region, to: &state)
            return
        }
        invalidateGlobals(effects, at: node, in: region, state: &state)
        apply(walrus, from: bounds.upperBound, in: region, to: &state)
        // Iteration, the body, and any condition can raise partway through.
        forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
    }

    private mutating func comprehensionEffects(
        body: SyntaxNode,
        clauses: [SyntaxNode],
        first: IterableSnapshot,
        scope: Range<Int>,
        enclosing: Bindings,
        owner: Range<Int>
    ) -> Set<String> {
        let inner = Region(scope: scope, through: scope.upperBound)
        let firstIterable = Self.outermostIterable(in: clauses)
        // All targets are local from entry, even before the clause assigning them runs.
        let targets = Self.comprehensionTargets(in: clauses)
        var values = Dictionary(uniqueKeysWithValues: targets.map { ($0, State.unbound) })
        comprehensionsInProgress.append(Comprehension(scope: scope, enclosingScope: owner, enclosing: enclosing))
        for clause in clauses {
            guard clause.kind == "for_in_clause",
                  let target = clause.firstChild(fieldName: "left"), let source = clause.firstChild(fieldName: "right")
            else {
                visit(clause, in: inner, state: &values)
                continue
            }
            let eager = source.id == firstIterable?.id
            if !eager {
                visit(source, in: inner, state: &values)
            }
            let deferred = eager ? first.pending : deferredCall(of: source, in: values)
            if let deferred {
                let kind: PythonExecutionKind = clause.children.contains { $0.kind == "async" }
                    ? .asyncGenerator : .generator
                let writes = deferredWrites(deferred, kind: kind, at: source, in: inner, state: values)
                invalidateGlobals(writes, at: source, in: inner, state: &values)
            }
            let element = eager ? first.element : valueHint(source).iteration?.first.flatMap(\.self)
            let updates = Dictionary(uniqueKeysWithValues: Set(Self.pattern(target)).map { name in
                let inferred = target.kind == "identifier" ? element : nil
                let state = inferred.map { State.type(ReceiverTypeHint(type: $0)) }
                    ?? (binding(name, at: source.range.start.utf16Offset) == nil ? .variable : .unknown)
                return (name, state)
            })
            apply(updates, from: source.range.end.utf16Offset, in: inner, to: &values)
            record(updates, from: body.range.start.utf16Offset, in: inner.ending(at: body.range.end.utf16Offset))
        }
        visit(body, in: inner.ending(at: body.range.end.utf16Offset), state: &values)
        return comprehensionsInProgress.removeLast().writes
    }

    private static func comprehensionTargets(in clauses: [SyntaxNode]) -> Set<String> {
        Set(clauses.filter { $0.kind == "for_in_clause" }
            .compactMap { $0.firstChild(fieldName: "left") }.flatMap(pattern))
    }

    private func deferredComprehension(
        _ node: SyntaxNode, kind: PythonExecutionKind, first: IterableSnapshot, in region: Region, effects: Set<String>
    ) -> DeferredComprehension? {
        var inputs: Set<String>
        if let cached = transfers.comprehensionInputs[node.id] {
            inputs = cached
        } else {
            inputs = Self.comprehensionInputs(node)
            transfers.comprehensionInputs[node.id] = inputs
        }
        for recipe in first.pending?.comprehensions ?? [] where recipe.owner == region.scope && recipe.path == path {
            inputs.formUnion(recipe.inputs)
        }
        let offset = node.range.start.utf16Offset
        let live = inputs.contains { name in
            !hasStableEnclosingBinding(name, before: offset) ||
                namespace.hasLaterBinding(name, after: offset)
        }
        guard live || first.pending?.comprehensions.isEmpty == false else { return nil }
        let candidateScopes = [region.scope] + comprehensionsInProgress.map(\.enclosingScope)
        var possible = effects
        for scope in candidateScopes {
            let candidates = callableWrites(in: scope)
            for name in inputs {
                possible.formUnion(candidates[name] ?? [])
            }
        }
        for name in inputs {
            possible.formUnion(namespace.allCallableWrites(of: name))
        }
        for pending in first.pending?.comprehensions ?? [] {
            possible.formUnion(pending.possible)
        }
        return DeferredComprehension(
            node: node, owner: region.scope, path: path, kind: kind, first: first, inputs: inputs, possible: possible
        )
    }

    func deferredWrites(
        _ pending: PythonDeferredCall,
        kind: PythonExecutionKind? = nil,
        at node: SyntaxNode,
        in region: Region,
        state: Bindings,
        escaping: Bool = false
    ) -> Set<String> {
        var writes = kind.map { pending.writes[$0] ?? [] } ?? pending.writes.values
            .reduce(into: []) { $0.formUnion($1) }
        for recipe in pending.comprehensions where kind == nil || kind == recipe.kind {
            writes.formUnion(escaping ? recipe.possible : resolve(recipe, at: node, in: region, state: state))
        }
        return writes
    }

    private func resolve(
        _ recipe: DeferredComprehension, at node: SyntaxNode, in region: Region, state: Bindings
    ) -> Set<String> {
        let enclosing = recipe.owner == region.scope ? state : comprehensionsInProgress.reversed()
            .first { $0.enclosingScope == recipe.owner }?.enclosing
        guard recipe.path == path, let enclosing, let body = recipe.node.firstChild(fieldName: "body") else {
            return recipe.possible
        }
        var selected: Bindings = [:]
        let offset = node.range.start.utf16Offset
        let owned = callableWrites(in: recipe.owner)
        for name in recipe.inputs {
            let local = enclosing[name] ?? comprehensionsInProgress.reversed().lazy.compactMap {
                $0.enclosing[name]
            }.first
            selected[name] = local ?? namespace.binding(name, at: offset).map(State.init)
            if selected[name] == nil, owned[name]?.isEmpty == false {
                // A callable of the owning scope may be bound to this name, though this replay cannot see it.
                selected[name] = .unknown
            }
        }
        let key = ComprehensionInput(recipe: recipe, values: selected)
        if let cached = transfers.comprehensionEffects[key] {
            return cached
        }
        guard transfers.activeComprehensions.count < 16,
              transfers.activeComprehensions.insert(recipe.node.id).inserted
        else { return recipe.possible }
        defer { transfers.activeComprehensions.remove(recipe.node.id) }
        var isolated = isolatedForFinalizer()
        let clauses = recipe.node.children.filter { $0.id != body.id && $0.isNamed }
        var result = isolated.comprehensionEffects(
            body: body,
            clauses: clauses,
            first: recipe.first,
            scope: recipe.node.range.utf16Range,
            enclosing: selected,
            owner: recipe.owner
        )
        if selected.values.contains(.unknown) || selected.values.contains(.variable) {
            result.formUnion(recipe.possible)
        }
        transfers.comprehensionEffects[key] = result
        return result
    }

    private static func comprehensionInputs(_ node: SyntaxNode) -> Set<String> {
        var inputs: Set<String> = []
        var pending = comprehensionOperands(of: node, excluding: [], includeFirst: false)
        while let (part, masked) = pending.popLast() {
            if comprehensions.contains(part.kind) {
                pending += comprehensionOperands(of: part, excluding: masked, includeFirst: true)
            } else if part.kind == "identifier", part.fieldName != "attribute", part.fieldName != "name" {
                if !masked.contains(part.text) {
                    inputs.insert(part.text)
                }
            } else {
                pending += part.children.filter(\.isNamed).map { ($0, masked) }
            }
        }
        return inputs
    }

    private static func comprehensionOperands(
        of node: SyntaxNode, excluding masked: Set<String>, includeFirst: Bool
    ) -> [(SyntaxNode, Set<String>)] {
        let local = masked.union(comprehensionTargets(in: node.children))
        let first = outermostIterable(in: node.children)?.id
        return node.children.filter(\.isNamed).compactMap { child in
            guard child.kind == "for_in_clause" else { return (child, local) }
            guard let source = child.firstChild(fieldName: "right") else { return nil }
            return source.id == first ? (includeFirst ? (source, masked) : nil) : (source, local)
        }
    }

    private func callableWrites(in scope: Range<Int>) -> [String: Set<String>] {
        if let cached = transfers.callableWrites[scope] {
            return cached
        }
        guard let body = transfers.scopeBodies[scope] else { return [:] }
        var writes: [String: Set<String>] = [:]
        var aliases: [String: Set<String>] = [:]
        var pending = [body]
        while let node = pending.popLast() {
            let declaration = PythonEvaluatedExpressions.declaration(in: node)
            if ["function_definition", "lambda", "class_definition"].contains(declaration.kind) {
                if let name = declaration.firstChild(fieldName: "name"),
                   let effect = namespace.callable(at: declaration.range.start.utf16Offset)
                {
                    writes[name.text, default: []].formUnion(effect.writes)
                }
                continue
            }
            if node.kind == "assignment", let source = node.firstChild(fieldName: "right"),
               source.kind == "identifier"
            {
                aliases[source.text, default: []].formUnion(Self.targets(of: node))
            }
            pending += node.children.filter(\.isNamed)
        }
        for source in aliases.keys {
            let inherited = namespace.allCallableWrites(of: source)
            if !inherited.isEmpty {
                writes[source, default: []].formUnion(inherited)
            }
        }
        var changed = Array(writes.keys)
        while let source = changed.popLast() {
            let effects = writes[source] ?? []
            for alias in aliases[source] ?? [] where !effects.isSubset(of: writes[alias] ?? []) {
                writes[alias, default: []].formUnion(effects)
                changed.append(alias)
            }
        }
        transfers.callableWrites[scope] = writes
        return writes
    }
}
