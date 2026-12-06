/// Keeps script receiver hints on lexical bindings, with a separate range for each path through conditional code.
struct ScriptReceiverFlow {
    typealias Binding = MemberReceiverBindings.Binding
    typealias Evidence = MemberReceiverBindings.Evidence

    struct Context {
        let scope: Range<Int>
        let callable: Range<Int>
        let branch: Range<Int>?

        func inScope(_ range: Range<Int>) -> Self {
            Self(scope: range, callable: callable, branch: branch)
        }

        func inBranch(_ range: Range<Int>) -> Self {
            Self(scope: scope, callable: callable, branch: range)
        }
    }

    private enum Step {
        case visit(SyntaxNode, Context)
        case declaration(SyntaxNode, Context)
        case assignment(SyntaxNode, Context)
        case loop(SyntaxNode, Context)
        case loopEntry(SyntaxNode, Context)
        case call(SyntaxNode, Context)
        case join(SyntaxNode, [Range<Int>], hasFallthrough: Bool, at: Int?, Context)
    }

    let language: SourceLanguage
    let path: String
    var bindings: [String: [Binding]]
    private var declaredHints: [Location: ReceiverTypeHint] = [:]
    private var writes: [Range<Int>: [Location: ReceiverTypeHint]] = [:]

    init(entity: SourceEntity, language: SourceLanguage, annotations: [(String, ReceiverTypeHint)]) {
        self.language = language
        path = entity.path
        bindings = [:]
        let annotated = Dictionary(annotations, uniquingKeysWith: { _, latest in latest })
        let scope = entity.body.range.utf16Range
        for name in Set(entity.parameterNames ?? []).union(annotated.keys) {
            let hint = annotated[name]
            let erased = hint?.type == "any"
            if !erased, let hint, hint != ReceiverTypeHint() {
                declaredHints[Location(name: name, scope: scope)] = hint
            }
            MemberReceiverBindings.addBinding(
                name,
                hint: erased ? ReceiverTypeHint() : hint ?? ReceiverTypeHint(),
                evidence: hint == nil || erased ? .variable : .annotated,
                in: scope,
                scriptScope: scope,
                into: &bindings
            )
        }
    }

    mutating func collect(in body: SyntaxNode) {
        let range = body.range.utf16Range
        var pending = [Step.visit(body, Context(scope: range, callable: range, branch: nil))]
        var events: [Step] = []
        while let step = pending.popLast() {
            if case let .visit(node, context) = step {
                schedule(node, in: context, pending: &pending)
            } else {
                events.append(step)
            }
        }
        for event in events {
            switch event {
            case let .declaration(node, context): declare(node, in: context)
            case let .assignment(node, context): assign(node, in: context)
            case let .loop(node, context): enterLoop(node, in: context)
            case let .loopEntry(node, context): prepareLoop(node, in: context)
            case let .call(node, context): applyCallbackEffects(of: node, in: context)
            case let .join(node, branches, hasFallthrough, offset, context):
                join(node, branches: branches, hasFallthrough: hasFallthrough, at: offset, in: context)
            case .visit:
                break
            }
        }
    }

    private mutating func schedule(_ node: SyntaxNode, in parent: Context, pending: inout [Step]) {
        if scheduleCallable(node, in: parent, pending: &pending) {
            return
        }
        let context = Self.scopes.contains(node.kind) ? parent.inScope(node.range.utf16Range) : parent
        if ["class_declaration", "abstract_class_declaration"].contains(node.kind) {
            seedClass(node, in: context.scope)
        }
        if node.kind == "catch_clause", let parameter = node.firstChild(fieldName: "parameter") {
            seed(parameter, in: context.scope)
        }
        if node.kind == "lexical_declaration" || node.kind == "variable_declaration" {
            scheduleDeclarations(node, in: context, pending: &pending)
            return
        }
        if Self.assignments.contains(node.kind) {
            pending.append(.assignment(node, context))
        } else if node.kind == "call_expression" {
            pending.append(.call(node, context))
        }
        let branches = Self.branches(of: node)
        let finalizer = node.kind == "try_statement" ? node.firstChild(fieldName: "finalizer") : nil
        let branchRanges = branches.map(\.range.utf16Range)
        if !branches.isEmpty, finalizer == nil {
            pending.append(.join(
                node,
                branchRanges,
                hasFallthrough: node.kind != "if_statement" && node.kind != "ternary_expression" || branches.count == 1,
                at: nil,
                parent
            ))
        }
        scheduleChildren(
            of: node,
            in: context,
            parent: parent,
            branches: branches,
            finalizer: finalizer,
            pending: &pending
        )
    }

    private mutating func scheduleChildren(
        of node: SyntaxNode,
        in context: Context,
        parent: Context,
        branches: [SyntaxNode],
        finalizer: SyntaxNode?,
        pending: inout [Step]
    ) {
        let branchRanges = branches.map(\.range.utf16Range)
        for child in node.children.reversed() where child.isNamed {
            if branches.contains(where: { $0.id == child.id }) {
                let branch = context.inBranch(child.range.utf16Range)
                pending.append(.visit(child, branch))
                if node.kind == "for_in_statement" {
                    if let kind = node.firstChild(fieldName: "kind"), let pattern = node.firstChild(fieldName: "left") {
                        seed(pattern, in: kind.text == "var" ? context.callable : context.scope)
                    }
                    pending.append(.loop(node, branch))
                    pending.append(.loopEntry(node, context))
                } else if node.kind == "do_statement"
                    || node.kind == "for_statement" && child.fieldName == "body"
                    && node.firstChild(fieldName: "condition") == nil
                {
                    pending.append(.loopEntry(node, context))
                }
            } else {
                pending.append(.visit(child, context))
                if ["for_statement", "while_statement"].contains(node.kind), child.fieldName == "condition" {
                    pending.append(.loopEntry(node, context))
                }
                if child.id == finalizer?.id {
                    pending.append(.join(
                        node, branchRanges, hasFallthrough: true, at: child.range.start.utf16Offset, parent
                    ))
                }
            }
        }
    }

    private mutating func seedClass(_ node: SyntaxNode, in scope: Range<Int>) {
        guard let name = node.firstChild(fieldName: "name"),
              let body = node.firstChild(fieldName: "body")
        else { return }
        seed(name.text, in: scope)
        let declaration = ScriptLocalClassID(path: path, offset: node.range.start.utf16Offset)
        MemberReceiverBindings.addBinding(
            name.text,
            hint: ReceiverTypeHint(),
            evidence: .known,
            in: body.range.start.utf16Offset ..< scope.upperBound,
            scriptScope: scope,
            scriptClassDeclaration: declaration,
            into: &bindings
        )
    }

    private mutating func scheduleCallable(_ node: SyntaxNode, in parent: Context, pending: inout [Step]) -> Bool {
        guard Self.callables.contains(node.kind), let body = node.firstChild(fieldName: "body") else { return false }
        if node.kind.hasSuffix("_declaration"), let name = node.firstChild(fieldName: "name") {
            seed(name, in: parent.scope)
            MemberReceiverBindings.addBinding(
                name.text,
                hint: ReceiverTypeHint(),
                evidence: .known,
                in: parent.scope,
                scriptScope: parent.scope,
                scriptCallable: node,
                into: &bindings
            )
        }
        let range = body.range.utf16Range
        bindParameters(of: node, in: range)
        pending.append(.visit(body, Context(scope: range, callable: range, branch: nil)))
        return true
    }

    private mutating func scheduleDeclarations(_ node: SyntaxNode, in context: Context, pending: inout [Step]) {
        let isVar = node.kind == "variable_declaration"
        let scope = isVar ? context.callable : context.scope
        // Iteration is reversed because both the initializer and its write go onto the work stack.
        for declaration in node.children.reversed() where declaration.kind == "variable_declarator" {
            guard let pattern = declaration.firstChild(fieldName: "name") else { continue }
            seed(pattern, in: scope)
            if let value = declaration.firstChild(fieldName: "value") {
                pending.append(.declaration(declaration, context.inScope(scope)))
                pending.append(.visit(value, context))
            } else if !isVar || declaration.firstChild(fieldName: "type") != nil {
                pending.append(.declaration(declaration, context.inScope(scope)))
            }
        }
    }

    private static func branches(of node: SyntaxNode) -> [SyntaxNode] {
        switch node.kind {
        case "if_statement", "ternary_expression":
            ["consequence", "alternative"].compactMap { node.firstChild(fieldName: $0) }
        case "try_statement":
            ["body", "handler"].compactMap { node.firstChild(fieldName: $0) }
        case "for_statement":
            ["body", "increment"].compactMap { node.firstChild(fieldName: $0) }
        case "do_statement", "for_in_statement", "while_statement":
            node.firstChild(fieldName: "body").map { [$0] } ?? []
        case "switch_body":
            node.children.filter { $0.kind == "switch_case" || $0.kind == "switch_default" }
        case "switch_statement":
            node.firstChild(fieldName: "body").map { [$0] } ?? []
        case "binary_expression" where ["&&", "||", "??"].contains(node.firstChild(fieldName: "operator")?.text ?? ""):
            node.firstChild(fieldName: "right").map { [$0] } ?? []
        default:
            []
        }
    }

    private mutating func bindParameters(of node: SyntaxNode, in scope: Range<Int>) {
        let parameters = node.firstChild(fieldName: "parameters")?.children.filter(\.isNamed)
            ?? node.firstChild(fieldName: "parameter").map { [$0] } ?? []
        for parameter in parameters {
            let pattern = parameter.firstChild(fieldName: "pattern") ?? parameter
            let annotation = parameter.firstChild(fieldName: "type")
            let hint = annotation.map(annotatedHint) ?? ReceiverTypeHint()
            let typed = pattern.kind == "identifier" && annotation != nil && hint.type != "any"
            let permitsHint = node.kind == "arrow_function" || node.kind == "function_expression"
            for name in Self.names(in: pattern) {
                let shadows = binding(name, at: scope.lowerBound, excluding: scope) != nil
                let evidence: Evidence = typed ? .annotated : permitsHint && !shadows ? .variable : .known
                if typed, hint != ReceiverTypeHint() {
                    declaredHints[Location(name: name, scope: scope)] = hint
                }
                MemberReceiverBindings.addBinding(
                    name,
                    hint: typed ? hint : ReceiverTypeHint(),
                    evidence: evidence,
                    in: scope,
                    scriptScope: scope,
                    into: &bindings
                )
            }
        }
    }

    private mutating func seed(_ pattern: SyntaxNode, in scope: Range<Int>) {
        for name in Self.names(in: pattern) {
            seed(name, in: scope)
        }
    }

    private mutating func seed(_ name: String, in scope: Range<Int>) {
        guard bindings[name]?.contains(where: { $0.scriptScope == scope }) != true else { return }
        MemberReceiverBindings.addBinding(
            name, hint: ReceiverTypeHint(), evidence: .known, in: scope, scriptScope: scope, into: &bindings
        )
    }

    private mutating func declare(_ node: SyntaxNode, in context: Context) {
        guard let pattern = node.firstChild(fieldName: "name") else { return }
        let value = node.firstChild(fieldName: "value")
        let annotation = node.firstChild(fieldName: "type")
        let stated = annotation.map(annotatedHint)
        let erased = stated?.type == "any"
        let hint = erased ? ReceiverTypeHint() : stated ?? literal(value)
        for name in Self.names(in: pattern) {
            if pattern.kind == "identifier", !erased, let stated, stated != ReceiverTypeHint() {
                declaredHints[Location(name: name, scope: context.scope)] = stated
            }
            let known = binding(name, at: node.range.start.utf16Offset, excluding: context.scope) != nil
                || value?.kind == "new_expression" && hint == ReceiverTypeHint()
            apply(
                name,
                hint: pattern.kind == "identifier" ? hint : ReceiverTypeHint(),
                evidence: annotation != nil && !erased ? .annotated : known ? .known : .variable,
                callable: pattern.kind == "identifier" ? callback(value) : nil,
                from: node.range.end.utf16Offset,
                scope: context.scope,
                in: context
            )
        }
    }

    private mutating func assign(_ node: SyntaxNode, in context: Context) {
        guard let target = node.firstChild(fieldName: "left") ?? node.firstChild(fieldName: "argument")
        else { return }
        let hint = node.kind == "assignment_expression" && target.kind == "identifier"
            ? literal(node.firstChild(fieldName: "right")) : ReceiverTypeHint()
        for name in Self.names(in: target) {
            guard let scope = binding(name, at: target.range.start.utf16Offset)?.scriptScope else { continue }
            let effective = assignedHint(hint, to: Location(name: name, scope: scope))
            let callable = node.kind == "assignment_expression" && target.kind == "identifier"
                ? callback(node.firstChild(fieldName: "right")) : nil
            let end = node.range.end.utf16Offset
            apply(name, hint: effective, callable: callable, from: end, scope: scope, in: context)
        }
    }

    private mutating func enterLoop(_ node: SyntaxNode, in context: Context) {
        guard let pattern = node.firstChild(fieldName: "left"), let right = node.firstChild(fieldName: "right"),
              let body = node.firstChild(fieldName: "body")
        else { return }
        let former = binding(pattern.text, at: right.range.start.utf16Offset)
        let hint = binding(right.text, at: right.range.start.utf16Offset)?.hint ?? literal(right)
        let type = node.firstChild(fieldName: "operator")?.text == "of" ? hint.iteration?.first.flatMap(\.self) : nil
        let kind = node.firstChild(fieldName: "kind")?.text
        let declared = kind == nil && language == .typescript ? former?.scriptScope.flatMap { scope in
            declaredHints[Location(name: pattern.text, scope: scope)]
        } : nil
        let loopHint = declared ?? ReceiverTypeHint(type: pattern.kind == "identifier" ? type : nil)
        let start = body.range.start.utf16Offset
        for name in Self.names(in: pattern) {
            let newBlockBinding = kind == "let" || kind == "const"
            let former = binding(name, at: right.range.start.utf16Offset)
            let freshVar = kind == "var" && former?.from == context.callable.lowerBound
                && former?.evidence == .known && former?.hint == ReceiverTypeHint() && former?.scriptCallable == nil
            let shadowed = binding(name, at: right.range.start.utf16Offset, excluding: context.scope) != nil
            let heuristic = loopHint == ReceiverTypeHint() && (newBlockBinding && !shadowed || freshVar)
            let evidence: Evidence = heuristic ? .variable : .known
            let scope: Range<Int>? = switch kind {
            case "var": context.callable
            case "let", "const": context.scope
            default: binding(name, at: right.range.start.utf16Offset)?.scriptScope
            }
            if let scope {
                apply(name, hint: loopHint, evidence: evidence, from: start, scope: scope, in: context)
            } else {
                let range = body.range.utf16Range
                MemberReceiverBindings.addBinding(
                    name,
                    hint: loopHint,
                    evidence: .known,
                    in: range,
                    scriptScope: range,
                    into: &bindings
                )
            }
        }
    }

    private mutating func join(
        _ node: SyntaxNode, branches: [Range<Int>], hasFallthrough: Bool, at offset: Int?, in context: Context
    ) {
        let changes = branches.map { writes.removeValue(forKey: $0) ?? [:] }
        let locations = Set(changes.flatMap(\.keys))
        let start = (node.firstChild(fieldName: "condition") ?? node.firstChild(fieldName: "right"))?
            .range.end.utf16Offset ?? node.range.start.utf16Offset
        let end = offset ?? node.range.end.utf16Offset
        for location in locations where end < location.scope.upperBound {
            guard let incoming = binding(location.name, at: start, in: location.scope) else { continue }
            var hints = Set(changes.map { $0[location] ?? incoming.hint })
            if hasFallthrough {
                hints.insert(incoming.hint)
            }
            let hint = hints.count == 1 ? hints.first ?? ReceiverTypeHint() : ReceiverTypeHint()
            apply(location.name, hint: assignedHint(hint, to: location), from: end, scope: location.scope, in: context)
        }
    }

    private func assignedHint(_ hint: ReceiverTypeHint, to location: Location) -> ReceiverTypeHint {
        hint == ReceiverTypeHint() ? declaredHints[location] ?? hint : hint
    }

    private mutating func apply(
        _ name: String,
        hint: ReceiverTypeHint,
        evidence: Evidence = .known,
        callable: SyntaxNode? = nil,
        from start: Int,
        scope: Range<Int>,
        in context: Context
    ) {
        if let branch = context.branch {
            writes[branch, default: [:]][Location(name: name, scope: scope)] = hint
        }
        let end = min(scope.upperBound, context.callable.upperBound, context.branch?.upperBound ?? scope.upperBound)
        MemberReceiverBindings.addBinding(
            name,
            hint: hint,
            evidence: evidence,
            in: start ..< max(start, end),
            scriptScope: scope,
            scriptCallable: callable,
            into: &bindings
        )
    }

    private func annotatedHint(_ annotation: SyntaxNode) -> ReceiverTypeHint {
        let hint = ReceiverTypeHint.read(MemberDeclarations.leaves(of: annotation).map(\.text), language: language)
        guard let name = hint.type,
              let local = binding(name, at: annotation.range.start.utf16Offset)?.scriptClassDeclaration
        else { return hint }
        return ReceiverTypeHint(scriptClass: local)
    }

    func literal(_ value: SyntaxNode?) -> ReceiverTypeHint {
        if value?.kind == "new_expression", let name = value?.firstChild(fieldName: "constructor"),
           name.kind == "identifier",
           let local = binding(name.text, at: name.range.start.utf16Offset)?.scriptClassDeclaration
        {
            return ReceiverTypeHint(scriptClass: local)
        }
        return MemberReceiverBindings.inferredLiteral(value, language: language) { root in
            binding(root.text, at: root.range.start.utf16Offset) != nil
        }
    }

    private func binding(
        _ name: String, at offset: Int, in scope: Range<Int>? = nil, excluding excluded: Range<Int>? = nil
    ) -> Binding? {
        MemberReceiverBindings.lexicalBinding(in: bindings[name] ?? [], at: offset, in: scope, excluding: excluded)
    }

    private static func names(in pattern: SyntaxNode) -> [String] {
        var names: [String] = []
        var pending = [pattern]
        while let node = pending.popLast() {
            switch node.kind {
            case "identifier", "shorthand_property_identifier_pattern":
                names.append(node.text)
            case "pair_pattern":
                if let value = node.firstChild(fieldName: "value") {
                    pending.append(value)
                }
            case "assignment_pattern", "object_assignment_pattern":
                if let lhs = node.firstChild(fieldName: "left") {
                    pending.append(lhs)
                }
            case "array_pattern", "object_pattern", "rest_pattern":
                pending.append(contentsOf: node.children.reversed())
            default:
                break
            }
        }
        return names
    }

    private static let assignments: Set<String> = [
        "assignment_expression",
        "augmented_assignment_expression",
        "update_expression"
    ]
    private static let callables: Set<String> = [
        "arrow_function", "function_declaration", "function_expression", "generator_function",
        "generator_function_declaration", "method_definition"
    ]
    private static let scopes: Set<String> = [
        "statement_block", "for_in_statement", "for_statement", "switch_body", "catch_clause"
    ]
}

private extension ScriptReceiverFlow {
    struct Location: Hashable {
        let name: String
        let scope: Range<Int>
    }

    /// Writes that can change an existing lexical binding. Property mutation does not rebind its receiver.
    struct Mutation {
        let location: Location
        let hint: ReceiverTypeHint
    }

    func mutations(in roots: [SyntaxNode]) -> [Mutation] {
        var pending = roots
        var visitedClosures: Set<StableID> = []
        var result: [Mutation] = []
        while let node = pending.popLast() {
            guard !Self.callables.contains(node.kind) else { continue }
            if node.kind == "call_expression" {
                for closure in callbacks(in: node) where visitedClosures.insert(closure.id).inserted {
                    if let body = closure.firstChild(fieldName: "body") {
                        pending.append(body)
                    }
                }
            }
            let (target, value) = Self.writtenValue(of: node)
            if let target {
                let hint = target.kind == "identifier" ? literal(value) : ReceiverTypeHint()
                let position = target.range.start.utf16Offset
                for name in Self.names(in: target) {
                    if let scope = binding(name, at: position)?.scriptScope {
                        result.append(Mutation(location: Location(name: name, scope: scope), hint: hint))
                    }
                }
            }
            pending.append(contentsOf: node.children.filter(\.isNamed))
        }
        return result
    }

    static func writtenValue(of node: SyntaxNode) -> (SyntaxNode?, SyntaxNode?) {
        switch node.kind {
        case "assignment_expression":
            (node.firstChild(fieldName: "left"), node.firstChild(fieldName: "right"))
        case "augmented_assignment_expression", "update_expression", "for_in_statement":
            (node.firstChild(fieldName: "left") ?? node.firstChild(fieldName: "argument"), nil)
        case "variable_declarator":
            if let value = node.firstChild(fieldName: "value") {
                (node.firstChild(fieldName: "name"), value)
            } else {
                (nil, nil)
            }
        default:
            (nil, nil)
        }
    }

    mutating func prepareLoop(_ node: SyntaxNode, in context: Context) {
        guard let body = node.firstChild(fieldName: "body") else { return }
        let condition = node.firstChild(fieldName: "condition")
        let bodyStart = body.range.start.utf16Offset
        let start = min(condition?.range.start.utf16Offset ?? bodyStart, bodyStart)
        let roots = [body, condition, node.firstChild(fieldName: "increment")].compactMap(\.self)
        let byLocation = Dictionary(grouping: mutations(in: roots), by: \.location)
        for (location, changes) in byLocation where location.scope.contains(start) {
            guard let incoming = binding(location.name, at: start, in: location.scope),
                  changes.contains(where: { $0.hint == ReceiverTypeHint() || $0.hint != incoming.hint })
            else { continue }
            let end = min(
                location.scope.upperBound,
                context.callable.upperBound,
                node.range.end.utf16Offset,
                context.branch?.upperBound ?? context.callable.upperBound
            )
            MemberReceiverBindings.addBinding(
                location.name,
                hint: assignedHint(ReceiverTypeHint(), to: location),
                evidence: .known,
                in: start ..< max(start, end),
                scriptScope: location.scope,
                into: &bindings
            )
        }
    }

    mutating func applyCallbackEffects(of node: SyntaxNode, in context: Context) {
        let call = node.range.utf16Range
        var captures: Set<Location> = []
        for closure in callbacks(in: node) {
            guard let body = closure.firstChild(fieldName: "body") else { continue }
            let range = body.range.utf16Range
            let locations = mutations(in: [body]).map(\.location)
            captures.formUnion(locations.filter {
                $0.scope.contains(call.lowerBound) && $0.scope.count > range.count
                    && binding($0.name, at: call.lowerBound)?.scriptScope == $0.scope
            })
        }
        for location in captures {
            let hint = assignedHint(ReceiverTypeHint(), to: location)
            apply(location.name, hint: hint, from: call.upperBound, scope: location.scope, in: context)
        }
    }

    func callbacks(in call: SyntaxNode) -> [SyntaxNode] {
        let arguments = call.firstChild(fieldName: "arguments")?.children.filter(\.isNamed) ?? []
        return (arguments + (call.firstChild(fieldName: "function").map { [$0] } ?? [])).compactMap(callback)
    }

    func callback(_ value: SyntaxNode?) -> SyntaxNode? {
        guard var value else { return nil }
        while ["parenthesized_expression", "as_expression", "satisfies_expression"].contains(value.kind),
              let operand = value.children.first(where: { $0.isNamed && !$0.kind.hasSuffix("comment") })
        {
            value = operand
        }
        if Self.callables.contains(value.kind) {
            return value
        }
        guard value.kind == "identifier" else { return nil }
        return binding(value.text, at: value.range.start.utf16Offset)?.scriptCallable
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
            if best?.scriptScope.map({ $0.count > lexical.count }) ?? true {
                best = candidate
            }
        }
        return best
    }
}
