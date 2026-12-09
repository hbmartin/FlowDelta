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
        case enterCallable
        case leaveCallable
        case logicalStart(SyntaxNode)
        case logicalEnd(SyntaxNode, SyntaxNode, Context)
        case loop(SyntaxNode, Context)
        case loopEntry(SyntaxNode, Context)
        case call(SyntaxNode, Context)
        case enterAwait(SyntaxNode)
        case leaveAwait(SyntaxNode, Context)
        case join(SyntaxNode, [Range<Int>], hasFallthrough: Bool, at: Int?, Context)
        case iteratorTry(IteratorTryEvent)
    }

    let language: SourceLanguage
    let path: String
    let analysisScope: Range<Int>
    let fileNames: Set<String>
    let simpleConstructors: [String: Int]
    var immutableLocations: Set<Location> = []
    var lexicalInitializations: [Location: Int] = [:]
    var generatorFormalLocations: Set<Location> = []
    var hasAsyncIterators = false
    var iteratorResults: [Location: ScriptCallbackValue] = [:]
    var iteratorProgressLocations: Set<Location> = []
    var iteratorTries: [StableID: ScriptInvocationEffects.IteratorTryUpdates] = [:]
    var iteratorSchedules: [StableID: ScriptIteratorSchedule] = [:]
    var bindings: [String: [Binding]]
    var declaredHints: [Location: ReceiverTypeHint] = [:]
    var writes: [Range<Int>: [Location: Value]] = [:]
    var callableNodes: [StableID: SyntaxNode] = [:]
    var loopCallTargets: [StableID: Set<StableID>] = [:]
    var awaitedCalls: Set<StableID> = []
    var deferredWrites: [Range<Int>: Set<Mutation>] = [:]
    var detachedAtAwait: [Range<Int>: Set<Mutation>] = [:]
    private var scopesWithAwait: Set<Range<Int>> = []
    var loopLabels: [StableID: Set<String>] = [:]
    var unreachableLoopCalls: Set<StableID> = []
    /// The body of the entity this flow is for, when the flow runs from an enclosing function's body: bindings of
    /// scopes around it shadow nothing, as they don't exist in the entity's own flow.
    private let focus: Range<Int>?

    init(
        entity: SourceEntity,
        language: SourceLanguage,
        annotations: [(String, ReceiverTypeHint)],
        fileNames: Set<String> = [],
        simpleConstructors: [String: Int] = [:],
        focus: Range<Int>? = nil
    ) {
        self.focus = focus
        self.language = language
        path = entity.path
        analysisScope = entity.body.range.utf16Range
        self.fileNames = fileNames
        self.simpleConstructors = simpleConstructors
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
}

extension ScriptReceiverFlow {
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
        var logicalPaths: [Bool?] = []
        var enclosingPaths: [[Bool?]] = []
        for event in events {
            switch event {
            case .enterCallable:
                enclosingPaths.append(logicalPaths)
                logicalPaths = []
                continue
            case .leaveCallable:
                logicalPaths = enclosingPaths.removeLast()
                continue
            case let .logicalStart(node):
                let taken = logicalPaths.last == .some(false) ? false : logicalAssignmentTaken(node)
                logicalPaths.append(taken)
                continue
            case let .logicalEnd(node, right, context):
                let taken = logicalPaths.removeLast()
                if taken != false {
                    let branch = right.range.utf16Range
                    assign(node, in: context.inBranch(branch), definitelyTaken: true)
                    join(
                        node,
                        branches: [branch],
                        hasFallthrough: taken == nil,
                        at: nil,
                        context,
                        before: node.firstChild(fieldName: "left")?.range.end.utf16Offset
                    )
                }
                continue
            default:
                if logicalPaths.last == .some(false) {
                    continue
                }
            }
            execute(event)
        }
    }

    private mutating func execute(_ event: Step) {
        switch event {
        case let .declaration(node, context): declare(node, in: context)
        case let .assignment(node, context): assign(node, in: context)
        case let .loop(node, context): enterLoop(node, in: context)
        case let .loopEntry(node, context): prepareLoop(node, in: context)
        case let .call(node, context): applyCallbackEffects(
                of: node,
                in: context,
                canSuspend: scopesWithAwait.contains(context.callable)
            )
        case let .enterAwait(node):
            awaitedCalls.formUnion(joinedPromiseCalls(in: node).map(\.id))
        case let .leaveAwait(node, context): finishAwait(node, in: context)
        case let .join(node, branches, hasFallthrough, offset, context):
            join(node, branches: branches, hasFallthrough: hasFallthrough, at: offset, context)
        case let .iteratorTry(event): applyIteratorTry(event)
        case .visit, .logicalStart, .logicalEnd, .enterCallable, .leaveCallable:
            break
        }
    }

    private mutating func schedule(_ node: SyntaxNode, in parent: Context, pending: inout [Step]) {
        if scheduleCallable(node, in: parent, pending: &pending) {
            return
        }
        let context = Self.scopes.contains(node.kind) ? parent.inScope(node.range.utf16Range) : parent
        if node.kind == "labeled_statement" {
            let labeled = ScriptLoopCallbacks.labeledBody(of: node)
            if ScriptLoopCallbacks.loops.contains(labeled.body.kind) {
                loopLabels[labeled.body.id, default: []].formUnion(labeled.names)
            }
        }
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
        if Self.logicalOperator(node) != nil, let left = node.firstChild(fieldName: "left"),
           let right = node.firstChild(fieldName: "right")
        {
            pending.append(.logicalEnd(node, right, context))
            pending.append(.visit(right, context.inBranch(right.range.utf16Range)))
            pending.append(.logicalStart(node))
            pending.append(.visit(left, context))
            return
        }
        collectAwaitedCall(in: node)
        if node.kind == "await_expression",
           let operand = node.children.first(where: ScriptInvocationEffects.isOperand)
        {
            scopesWithAwait.insert(context.callable)
            pending.append(.leaveAwait(node, context))
            pending.append(.visit(operand, context))
            pending.append(.enterAwait(operand))
            return
        }
        if Self.assignments.contains(node.kind) {
            pending.append(.assignment(node, context))
        } else if Self.isInvocation(node) {
            pending.append(.call(node, context))
        }
        let branches = Self.branches(of: node)
        let finalizer = node.kind == "try_statement" ? node.firstChild(fieldName: "finalizer") : nil
        let branchRanges = branches.map(\.range.utf16Range)
        let isProtected = node.kind == "try_statement"
        scheduleIteratorTry(.leave(node, parent), protected: isProtected, pending: &pending)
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
        scheduleIteratorTry(.begin(node), protected: isProtected, pending: &pending)
    }

    private func scheduleIteratorTry(_ event: IteratorTryEvent, protected: Bool, pending: inout [Step]) {
        if protected {
            pending.append(.iteratorTry(event))
        }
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
                if node.kind == "try_statement", child.fieldName == "handler" {
                    pending.append(.iteratorTry(.enterHandler(node, child, branch)))
                }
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
                    pending.append(.iteratorTry(.enterFinalizer(node, child, context)))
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
        callableNodes[node.id] = node
        if node.kind.hasSuffix("_declaration"), let name = node.firstChild(fieldName: "name") {
            seed(name, in: parent.scope)
            MemberReceiverBindings.addBinding(
                name.text,
                hint: ReceiverTypeHint(),
                evidence: .known,
                in: parent.scope,
                scriptScope: parent.scope,
                scriptCallback: ScriptCallbackValue(targets: [node.id], truth: .truthy),
                into: &bindings
            )
        }
        let range = body.range.utf16Range
        bindParameters(of: node, in: range)
        pending.append(.leaveCallable)
        pending.append(.visit(body, Context(scope: range, callable: range, branch: nil)))
        pending.append(.enterCallable)
        if ScriptInvocationEffects.isGenerator(node) {
            if ScriptInvocationEffects.isAsync(node) {
                hasAsyncIterators = true
                iteratorSchedules[body.id] = ScriptIteratorSchedule(body: body)
            }
            let context = Context(scope: range, callable: range, branch: nil)
            for formal in callbackFormals(in: node) {
                schedulePatternCallables(in: formal, context: context, pending: &pending)
            }
        }
        return true
    }

    private mutating func scheduleDeclarations(_ node: SyntaxNode, in context: Context, pending: inout [Step]) {
        let isVar = node.kind == "variable_declaration"
        let scope = isVar ? context.callable : context.scope
        // Iteration is reversed because both the initializer and its write go onto the work stack.
        for declaration in node.children.reversed() where declaration.kind == "variable_declarator" {
            guard let pattern = declaration.firstChild(fieldName: "name") else { continue }
            seed(pattern, in: scope)
            if !isVar {
                let locations = Self.names(in: pattern).map { Location(name: $0, scope: scope) }
                for location in locations {
                    lexicalInitializations[location] = declaration.range.end.utf16Offset
                }
                if node.children.contains(where: { $0.kind == "const" }) {
                    immutableLocations.formUnion(locations)
                }
            }
            if let value = declaration.firstChild(fieldName: "value") {
                pending.append(.declaration(declaration, context.inScope(scope)))
                if pattern.kind != "identifier" {
                    schedulePatternCallables(in: pattern, context: context, pending: &pending)
                }
                pending.append(.visit(value, context))
            } else if !isVar || declaration.firstChild(fieldName: "type") != nil {
                pending.append(.declaration(declaration, context.inScope(scope)))
            }
        }
    }

    static func branches(of node: SyntaxNode) -> [SyntaxNode] {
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
        let generator = ScriptInvocationEffects.isGenerator(node)
        let visible = generator ? (parameters.first?.range.start.utf16Offset ?? scope.lowerBound) ..< scope.upperBound
            : scope
        for parameter in parameters {
            let pattern = parameter.firstChild(fieldName: "pattern") ?? parameter
            let annotation = parameter.firstChild(fieldName: "type")
            let hint = annotation.map(annotatedHint) ?? ReceiverTypeHint()
            let typed = pattern.kind == "identifier" && annotation != nil && hint.type != "any"
            let permitsHint = node.kind == "arrow_function" || node.kind == "function_expression"
            for name in Self.names(in: pattern) {
                let shadows = shadows(name, at: scope.lowerBound, excluding: scope)
                let variable = scope == focus || permitsHint && !shadows
                let evidence: Evidence = typed ? .annotated : variable ? .variable : .known
                if typed, hint != ReceiverTypeHint() {
                    declaredHints[Location(name: name, scope: scope)] = hint
                }
                if generator {
                    let location = Location(name: name, scope: scope)
                    lexicalInitializations[location] = parameter.range.end.utf16Offset
                    generatorFormalLocations.insert(location)
                }
                MemberReceiverBindings.addBinding(
                    name,
                    hint: typed ? hint : ReceiverTypeHint(),
                    evidence: evidence,
                    in: visible,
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
        if let value, ["array_pattern", "object_pattern"].contains(pattern.kind) {
            var replay = ScriptInvocationEffects(flow: self, node: node)
            let effects = replay.patternEffects(pattern, source: value, declaring: true)
            publishCallbackWrites(effects.writes, definite: effects.definite, after: node, in: context)
            return
        }
        let annotation = node.firstChild(fieldName: "type")
        let stated = annotation.map(annotatedHint)
        let erased = stated?.type == "any"
        let hint = erased ? ReceiverTypeHint() : stated ?? literal(value)
        for name in Self.names(in: pattern) {
            if pattern.kind == "identifier", !erased, let stated, stated != ReceiverTypeHint() {
                declaredHints[Location(name: name, scope: context.scope)] = stated
            }
            let known = shadows(name, at: node.range.start.utf16Offset, excluding: context.scope)
                || value?.kind == "new_expression" && hint == ReceiverTypeHint()
            apply(
                name,
                hint: pattern.kind == "identifier" ? hint : ReceiverTypeHint(),
                evidence: annotation != nil && !erased ? .annotated : known ? .known : .variable,
                callback: pattern.kind == "identifier" ? callbackValue(of: value) : ScriptCallbackValue(),
                from: node.range.end.utf16Offset,
                scope: context.scope,
                in: context
            )
        }
    }

    private mutating func assign(_ node: SyntaxNode, in context: Context, definitelyTaken: Bool = false) {
        guard let target = node.firstChild(fieldName: "left") ?? node.firstChild(fieldName: "argument")
        else { return }
        let hint = node.kind == "assignment_expression" && target.kind == "identifier"
            ? literal(node.firstChild(fieldName: "right")) : ReceiverTypeHint()
        for name in Self.names(in: target) {
            guard let scope = binding(name, at: target.range.start.utf16Offset)?.scriptScope else { continue }
            let effective = assignedHint(hint, to: Location(name: name, scope: scope))
            let old = binding(name, at: target.range.start.utf16Offset, in: scope)?.scriptCallback
                ?? ScriptCallbackValue()
            let taken = definitelyTaken ? true : Self.assignmentTaken(node, old: old)
            guard taken != false else { continue }
            let rhs = Self.writtenValue(of: node).1
            let new = target.kind == "identifier" ? callbackValue(of: rhs) : ScriptCallbackValue()
            let callback = taken == true ? new : old.joined(with: new)
            let end = node.range.end.utf16Offset
            apply(name, hint: effective, callback: callback, from: end, scope: scope, in: context)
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
        let local = pattern.kind == "identifier" && node.firstChild(fieldName: "operator")?.text == "of"
            ? hint.scriptElementClass : nil
        let loopHint = declared ?? (local.map { ReceiverTypeHint(scriptClass: $0) }
            ?? ReceiverTypeHint(type: pattern.kind == "identifier" ? type : nil))
        let start = body.range.start.utf16Offset
        for name in Self.names(in: pattern) {
            let newBlockBinding = kind == "let" || kind == "const"
            let former = binding(name, at: right.range.start.utf16Offset)
            let freshVar = kind == "var" && former?.from == context.callable.lowerBound
                && former?.evidence == .known && former?.hint == ReceiverTypeHint() && former?.scriptCallables
                .isEmpty == true
            let shadowed = shadows(name, at: right.range.start.utf16Offset, excluding: context.scope)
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

    func annotatedHint(_ annotation: SyntaxNode) -> ReceiverTypeHint {
        let hint = ReceiverTypeHint.read(MemberDeclarations.leaves(of: annotation).map(\.text), language: language)
        let offset = annotation.range.start.utf16Offset
        if let name = hint.type, let local = binding(name, at: offset)?.scriptClassDeclaration {
            return ReceiverTypeHint(scriptClass: local)
        }
        if let name = hint.iteration?.first.flatMap(\.self),
           let local = binding(name, at: offset)?.scriptClassDeclaration
        {
            return ReceiverTypeHint(scriptElementClass: local)
        }
        return hint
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

    func binding(
        _ name: String, at offset: Int, in scope: Range<Int>? = nil, excluding excluded: Range<Int>? = nil
    ) -> Binding? {
        MemberReceiverBindings.lexicalBinding(in: bindings[name] ?? [], at: offset, in: scope, excluding: excluded)
    }

    /// Whether a scope other than `excluded` binds the name at the offset, leaving out the scopes around `focus`.
    private func shadows(_ name: String, at offset: Int, excluding excluded: Range<Int>) -> Bool {
        (bindings[name] ?? []).contains { candidate in
            guard candidate.from <= offset, offset < candidate.through, let lexical = candidate.scriptScope,
                  lexical != excluded
            else { return false }
            guard let focus, lexical != focus else { return true }
            return !(lexical.lowerBound <= focus.lowerBound && focus.upperBound <= lexical.upperBound)
        }
    }

    private static let assignments: Set<String> = [
        "assignment_expression",
        "augmented_assignment_expression",
        "update_expression"
    ]
    static let callables: Set<String> = [
        "arrow_function", "function_declaration", "function_expression", "generator_function",
        "generator_function_declaration", "method_definition"
    ]
    private static let scopes: Set<String> = [
        "statement_block", "for_in_statement", "for_statement", "switch_body", "catch_clause"
    ]
}

extension ScriptReceiverFlow {
    /// Replay evaluates pattern expressions only after extracting the source value.
    /// Gather callable and await metadata here without applying the pattern's conditional writes.
    private mutating func schedulePatternCallables(
        in pattern: SyntaxNode, context: Context, pending: inout [Step]
    ) {
        var nodes = [pattern]
        while let node = nodes.popLast() {
            if !scheduleCallable(node, in: context, pending: &pending) {
                collectAwaitedCall(in: node)
                nodes.append(contentsOf: node.children.filter(\.isNamed))
            }
        }
    }

    private mutating func collectAwaitedCall(in node: SyntaxNode) {
        if node.kind == "await_expression",
           let operand = node.children.first(where: { $0.isNamed && !$0.kind.hasSuffix("comment") })
        {
            awaitedCalls.formUnion(Self.resultCalls(in: operand).map(\.id))
        }
    }

    static func names(in pattern: SyntaxNode) -> [String] {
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
}
