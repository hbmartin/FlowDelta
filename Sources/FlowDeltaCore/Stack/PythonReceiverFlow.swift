/// Syntax shared by lexical Python binding and receiver analysis.
package enum PythonEvaluatedExpressions {
    package static func declaration(in node: SyntaxNode) -> SyntaxNode {
        node.kind == "decorated_definition" ? node.firstChild(fieldName: "definition") ?? node : node
    }

    /// Defaults and decorators run before the new scope is entered.
    package static func beforeBody(of node: SyntaxNode) -> [SyntaxNode] {
        let definition = declaration(in: node)
        let decorators = node.kind == "decorated_definition" ? node.children.filter { $0.kind == "decorator" } : []
        let defaults = definition.firstChild(fieldName: "parameters")?.children
            .compactMap { $0.firstChild(fieldName: "value") } ?? []
        return decorators + defaults
    }
}

struct PythonReceiverFlow {
    struct Region {
        let scope: Range<Int>
        let through: Int

        func ending(at offset: Int) -> Self {
            Self(scope: scope, through: offset)
        }
    }

    struct LoopExits {
        let scope: Range<Int>
        let checkpoint: Int
        var breaks: [Bindings] = []
        var continues: [Bindings] = []
    }

    let transfers: Transfers
    let namespace: PythonReceiverNamespace
    private let path: String

    var bindings: [String: [MemberReceiverBindings.Binding]] = [:]
    var loops: [LoopExits] = []
    enum ExitKind: Hashable {
        case returning
        case raising(String?)
    }

    struct AbruptExit {
        let kind: ExitKind
        let delta: Bindings

        func after(_ input: Bindings) -> Self {
            Self(kind: kind, delta: input.merging(delta) { _, newer in newer })
        }
    }

    struct SuiteOutcome {
        var normal: Bindings?
        var abrupt: [AbruptExit]
    }

    private final class ExitJoin {
        var cursor = 0
        var overlayNames: Set<String> = []
        var delta: Bindings = [:]
    }

    private final class ExitCollector {
        let scope: Range<Int>
        private var journal: [String] = []
        private var entryValues: [String: State?] = [:]
        private var byKind: [ExitKind: ExitJoin] = [:]
        private var order: [ExitKind] = []

        init(scope: Range<Int>) {
            self.scope = scope
        }

        func record(_ name: String, previous: State?) {
            if entryValues[name] == nil {
                entryValues[name] = .some(previous)
            }
            journal.append(name)
        }

        func append(_ exit: AbruptExit, in state: Bindings) {
            let previous = byKind[exit.kind]
            let joined = previous ?? ExitJoin()
            if previous == nil {
                order.append(exit.kind)
                byKind[exit.kind] = joined
            }
            var names = Set(journal[joined.cursor...])
            names.formUnion(joined.overlayNames)
            names.formUnion(exit.delta.keys)
            for name in names {
                let current = exit.delta[name] ?? state[name]
                let baseline = entryValues[name] ?? state[name]
                if let value = joined.delta[name] {
                    joined.delta[name] = PythonReceiverFlow.joined([value, current ?? .unknown])
                } else if current != baseline {
                    let value = current ?? .unknown
                    joined.delta[name] = previous == nil
                        ? value : PythonReceiverFlow.joined([baseline ?? .unknown, value])
                }
            }
            joined.cursor = journal.count
            joined.overlayNames = Set(exit.delta.keys)
        }

        var exits: [AbruptExit] {
            order.compactMap { kind in byKind[kind].map { AbruptExit(kind: kind, delta: $0.delta) } }
        }
    }

    private var exitCollectors: [ExitCollector] = []
    var handledExceptions: [String?] = []
    private var journal: [(name: String, previous: State?)] = []
    private var journalScopes: [Range<Int>] = []
    private var classPath: [String] = []
    /// The write sites of each enclosing function body being visited, innermost last.
    private var enclosingWrites: [[String: [Int]]] = []
    var globalNames: [Set<String>] = []

    init(
        entity: SourceEntity,
        annotations: [(String, ReceiverTypeHint)],
        captured: Bindings = [:],
        namespace: PythonReceiverNamespace = PythonReceiverNamespace()
    ) {
        transfers = Transfers()
        self.namespace = namespace
        path = entity.path
        let body = entity.body
        let scope = body.range.utf16Range
        let region = Region(scope: scope, through: scope.upperBound)
        var state: Bindings = [:]
        if entity.kind == .type {
            classPath = MemberIndex.typePath(of: entity)
        }
        if MemberDeclarations.isCallable(entity.kind) {
            let names = Self.lexicalNames(in: body)
            globalNames.append(names.globals)
            for (name, value) in captured where !names.globals.contains(name) {
                state[name] = value
            }
            for name in names.locals {
                state[name] = .unbound
            }
            for name in names.nonlocals {
                state[name] = .unknown
            }
        }
        let typed = Dictionary(annotations, uniquingKeysWith: { _, last in last })
        let parameters = Set(entity.parameterNames ?? []).union(typed.keys)
        for name in parameters {
            state[name] = typed[name].map(State.type) ?? .variable
        }
        if MemberDeclarations.isCallable(entity.kind) {
            enclosingWrites = [Self.writeSites(in: body, parameters: parameters)]
        }
        record(state, from: scope.lowerBound, in: region)
        visit(body, in: region, state: &state)
    }

    func constructor(_ type: String, at offset: Int, awaited: Bool = false) -> ReceiverTypeHint {
        if !type.contains("."), let lexical = binding(type, at: offset),
           let callable = lexical.pythonCallableEffects
        {
            return callable.kind.exposesResult(awaited: awaited) ? lexical.pythonCallResult ?? ReceiverTypeHint()
                : ReceiverTypeHint()
        }
        if !type.contains("."), binding(type, at: offset) == nil,
           let callable = namespace.callable(named: type, at: offset), callable.kind != .synchronous || awaited
        {
            return callable.kind.exposesResult(awaited: awaited) ? callable.annotatedResult ?? ReceiverTypeHint()
                : ReceiverTypeHint()
        }
        let hint = Self.constructor(type) { name in
            if let local = binding(name, at: offset) {
                return local
            }
            return awaited || type.contains(".") ? namespace.binding(name, at: offset)
                : namespace.nonImportBinding(name, at: offset)
        }
        guard awaited else { return hint }
        guard var imported = hint.pythonImport else { return ReceiverTypeHint() }
        imported.awaited = true
        return ReceiverTypeHint(pythonImport: imported)
    }

    func binding(_ name: String, at offset: Int) -> MemberReceiverBindings.Binding? {
        MemberReceiverBindings.lexicalBinding(in: bindings[name] ?? [], at: offset)
    }

    mutating func record(_ updates: [String: State], from start: Int, in region: Region) {
        guard start < region.through else { return }
        for (name, value) in updates {
            let hint: ReceiverTypeHint
            let evidence: MemberReceiverBindings.Evidence
            let imported: MemberReceiverBindings.PythonImportBinding?
            var classObject: String?
            var localClass: PythonModuleClass?
            var callResult: ReceiverTypeHint?
            var callable: PythonCallableEffects?
            var deferred: PythonDeferredCall?
            switch value {
            case .unbound, .unknown, .variable:
                hint = ReceiverTypeHint()
                evidence = value == .variable ? .variable : .known
                imported = nil
            case let .type(type):
                hint = type
                evidence = .known
                imported = nil
            case let .classObject(name):
                hint = ReceiverTypeHint()
                evidence = .known
                imported = nil
                classObject = name
            case let .localClass(declaration):
                hint = ReceiverTypeHint()
                evidence = .known
                imported = nil
                localClass = declaration
            case let .callable(effects, result):
                hint = ReceiverTypeHint()
                evidence = .known
                imported = nil
                callable = effects
                callResult = result
            case let .deferred(value):
                hint = ReceiverTypeHint()
                evidence = .known
                imported = nil
                deferred = value
            case let .imported(origin):
                hint = ReceiverTypeHint()
                evidence = .known
                imported = origin
            }
            MemberReceiverBindings.addBinding(
                name,
                hint: hint,
                evidence: evidence,
                in: start ..< region.through,
                scriptScope: region.scope,
                pythonImport: imported,
                pythonClassObject: classObject,
                pythonModuleClass: localClass,
                pythonCallResult: callResult,
                pythonCallableEffects: callable,
                pythonDeferredCall: deferred,
                into: &bindings
            )
        }
    }

    mutating func apply(
        _ updates: [String: State], from start: Int, in region: Region, to state: inout [String: State]
    ) {
        var changed: Bindings = [:]
        for (name, value) in updates where state[name] != value {
            if journalScopes.last == region.scope {
                journal.append((name, state[name]))
                recordExitMutation(name, previous: state[name], scope: region.scope)
            }
            state[name] = value
            changed[name] = value
        }
        record(changed, from: start, in: region)
    }

    /// A branch uses the current bindings and keeps only its writes when it exits.
    mutating func checkpoint(in region: Region) -> Int {
        journalScopes.append(region.scope)
        return journal.count
    }

    func changes(since checkpoint: Int, in state: Bindings) -> Bindings {
        var before: [String: State?] = [:]
        for entry in journal[checkpoint...] where before[entry.name] == nil {
            before[entry.name] = .some(entry.previous)
        }
        return before.reduce(into: [:]) { delta, entry in
            if state[entry.key] != entry.value {
                delta[entry.key] = state[entry.key]
            }
        }
    }

    func values(at checkpoint: Int, names: Set<String>) -> Bindings {
        var found: Bindings = [:]
        for entry in journal[checkpoint...] where names.contains(entry.name) && found[entry.name] == nil {
            found[entry.name] = entry.previous ?? .unbound
        }
        return found
    }

    mutating func restore(_ checkpoint: Int, state: inout Bindings) {
        let scope = journalScopes.removeLast()
        for entry in journal[checkpoint...].reversed() {
            recordExitMutation(entry.name, previous: state[entry.name], scope: scope)
            state[entry.name] = entry.previous
        }
        journal.removeSubrange(checkpoint...)
    }

    private func recordExitMutation(_ name: String, previous: State?, scope: Range<Int>) {
        for collector in exitCollectors where collector.scope == scope {
            collector.record(name, previous: previous)
        }
    }

    mutating func evaluate(
        _ node: SyntaxNode, in region: Region, startingWith updates: Bindings = [:], state: inout Bindings
    ) -> Bindings? {
        let start = checkpoint(in: region)
        apply(updates, from: node.range.start.utf16Offset, in: region, to: &state)
        let continues = visit(node, in: region, state: &state)
        let delta = continues ? changes(since: start, in: state) : nil
        restore(start, state: &state)
        return delta
    }

    mutating func evaluateAbrupt(
        _ node: SyntaxNode, in region: Region, startingWith updates: Bindings = [:], state: inout Bindings
    ) -> SuiteOutcome {
        let start = checkpoint(in: region)
        exitCollectors.append(ExitCollector(scope: region.scope))
        apply(updates, from: node.range.start.utf16Offset, in: region, to: &state)
        let continues = visit(node, in: region, state: &state)
        let normal = continues ? changes(since: start, in: state) : nil
        let exits = exitCollectors.removeLast().exits
        restore(start, state: &state)
        return SuiteOutcome(normal: normal, abrupt: exits)
    }

    /// False means this path leaves its current suite before the next statement.
    @discardableResult
    mutating func visit(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        let definition = PythonEvaluatedExpressions.declaration(in: node)
        switch definition.kind {
        case "function_definition", "lambda", "class_definition":
            visitDefinition(node, definition: definition, in: region, state: &state)
        case "if_statement":
            return visitIf(node, in: region, state: &state)
        case "boolean_operator":
            visitBoolean(node, in: region, state: &state)
        case "await":
            return visitAwait(node, in: region, state: &state)
        case "for_statement", "while_statement":
            return visitLoop(node, in: region, state: &state)
        case "break_statement", "continue_statement":
            recordLoopExit(breaking: node.kind == "break_statement", in: region, state: state)
            return false
        case "return_statement", "raise_statement":
            return visitAbruptStatement(node, in: region, state: &state)
        case "match_statement":
            return visitMatch(node, in: region, state: &state)
        case "try_statement", "with_statement":
            return visitProtectedSuite(node, in: region, state: &state)
        case "import_statement", "import_from_statement":
            forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
            apply(Self.imports(in: node, after: state), from: node.range.end.utf16Offset, in: region, to: &state)
        case let kind where Self.comprehensions.contains(kind):
            visitComprehension(node, in: region, state: &state)
        default:
            return visitChildrenAndWrites(of: node, in: region, state: &state)
        }
        return true
    }

    mutating func forward(_ exits: [AbruptExit], in region: Region, state: Bindings) {
        guard let collector = exitCollectors.last, collector.scope == region.scope else { return }
        for exit in exits {
            collector.append(exit, in: state)
        }
    }

    private mutating func recordLoopExit(breaking: Bool, in region: Region, state: Bindings) {
        guard let last = loops.indices.last, loops[last].scope == region.scope else { return }
        if breaking {
            loops[last].breaks.append(changes(since: loops[last].checkpoint, in: state))
        } else {
            loops[last].continues.append(changes(since: loops[last].checkpoint, in: state))
        }
    }

    mutating func visitChildrenAndWrites(
        of node: SyntaxNode,
        in region: Region,
        state: inout Bindings
    ) -> Bool {
        if node.kind == "except_clause" || node.kind == "except_group_clause" {
            return visitHandler(node, in: region, state: &state)
        }
        for child in node.children where child.isNamed {
            if node.kind == "assignment", child.fieldName == "left", child.kind == "identifier" {
                continue
            }
            if !visit(child, in: region, state: &state) {
                return false
            }
        }
        if node.kind == "call" {
            applyCallEffects(of: node, in: region, state: &state)
        }
        if Self.interruptibleExpressions.contains(node.kind)
            || node.kind == "identifier" && state[node.text] == .unbound
        {
            forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
        }
        let names = Set(Self.targets(of: node))
        if names.isEmpty, node.kind == "assignment",
           let target = node.firstChild(fieldName: "left"), ["attribute", "subscript"].contains(target.kind),
           let value = node.firstChild(fieldName: "right"), let deferred = deferredCall(of: value, in: state)
        {
            invalidateGlobals(deferred.effects.writes, at: node, in: region, state: &state)
        }
        if !names.isEmpty {
            let hint = assignmentHint(of: node)
            let deferred = node.firstChild(fieldName: "right").flatMap { deferredCall(of: $0, in: state) }
            let function = node.firstChild(fieldName: "right")?.firstChild(fieldName: "function")
            let typeSpelling = function?.text.split(separator: ".").last?.first?.isUppercase == true
            let canGuess = ["assignment", "as_pattern"].contains(node.kind)
                && node.firstChild(fieldName: "type") == nil && !typeSpelling
            let updates = Dictionary(uniqueKeysWithValues: names.map { name -> (String, State) in
                if let deferred, node.firstChild(fieldName: "left")?.kind == "identifier",
                   node.firstChild(fieldName: "type") == nil
                {
                    return (name, .deferred(deferred))
                }
                if hint != ReceiverTypeHint() {
                    return (name, .type(hint))
                }
                let fresh = state[name] == .unbound || state[name] == .variable
                return (name, canGuess && fresh ? .variable : .unknown)
            })
            apply(
                updates,
                from: node.range.end.utf16Offset,
                in: region,
                to: &state
            )
        }
        return true
    }

    private static let interruptibleExpressions: Set<String> = [
        "call", "attribute", "subscript", "binary_operator", "comparison_operator", "unary_operator",
        "assert_statement"
    ]

    private mutating func visitHandler(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        let aliases = Self.exceptionAliases(in: node)
        for child in node.children where child.isNamed {
            if child.kind == "block" {
                apply(
                    Dictionary(uniqueKeysWithValues: aliases.map { ($0, State.unknown) }),
                    from: child.range.start.utf16Offset,
                    in: region,
                    to: &state
                )
            }
            if !visit(child, in: region, state: &state) {
                return false
            }
        }
        return true
    }

    private func assignmentHint(of node: SyntaxNode) -> ReceiverTypeHint {
        if node.kind == "named_expression" {
            return valueHint(node.firstChild(fieldName: "value"))
        }
        guard node.kind == "assignment", node.firstChild(fieldName: "left")?.kind == "identifier" else {
            return ReceiverTypeHint()
        }
        if let annotation = node.firstChild(fieldName: "type") {
            return Self.annotationHint(annotation)
        }
        return valueHint(node.firstChild(fieldName: "right"))
    }

    private mutating func visitBoolean(_ node: SyntaxNode, in region: Region, state: inout Bindings) {
        guard let left = node.firstChild(fieldName: "left"), let right = node.firstChild(fieldName: "right"),
              let op = node.firstChild(fieldName: "operator")?.text
        else { return }
        visit(left, in: region, state: &state)
        if let truth = Self.constantTruth(of: left) {
            if truth == (op == "and") {
                visit(right, in: region, state: &state)
            }
        } else {
            let rightRegion = region.ending(at: node.range.end.utf16Offset)
            if let evaluated = evaluate(right, in: rightRegion, state: &state) {
                merge([[:], evaluated], at: node.range.end.utf16Offset, in: region, into: &state)
            }
        }
    }

    static func constantTruth(of node: SyntaxNode) -> Bool? {
        switch node.kind {
        case "true":
            true
        case "false":
            false
        case "parenthesized_expression", "not_operator":
            node.children.first(where: \.isNamed).flatMap(constantTruth(of:))
                .map { node.kind == "not_operator" ? !$0 : $0 }
        case "boolean_operator":
            if let left = node.firstChild(fieldName: "left").flatMap(constantTruth(of:)) {
                if left == (node.firstChild(fieldName: "operator")?.text == "and") {
                    node.firstChild(fieldName: "right").flatMap(constantTruth(of:))
                } else {
                    left
                }
            } else {
                nil
            }
        default:
            nil
        }
    }

    private init(
        classPath: [String],
        path: String,
        transfers: Transfers,
        enclosingWrites: [[String: [Int]]],
        namespace: PythonReceiverNamespace,
        globalNames: [Set<String>],
        handledExceptions: [String?]
    ) {
        self.classPath = classPath
        self.path = path
        self.transfers = transfers
        self.namespace = namespace
        self.enclosingWrites = enclosingWrites
        self.globalNames = globalNames
        self.handledExceptions = handledExceptions
    }

    /// Replay with separate receiver observations and the same lexical write sites.
    func isolatedForFinalizer() -> Self {
        Self(
            classPath: classPath,
            path: path,
            transfers: transfers,
            enclosingWrites: enclosingWrites,
            namespace: namespace,
            globalNames: globalNames,
            handledExceptions: handledExceptions
        )
    }
}

extension PythonReceiverFlow {
    private mutating func visitDefinition(
        _ node: SyntaxNode, definition: SyntaxNode, in region: Region, state: inout [String: State]
    ) {
        for expression in PythonEvaluatedExpressions.beforeBody(of: node) {
            visit(expression, in: region, state: &state)
        }
        if definition.kind == "class_definition", let base = definition.firstChild(fieldName: "superclasses") {
            visit(base, in: region, state: &state)
        }
        if definition.kind != "class_definition", let body = definition.firstChild(fieldName: "body") {
            let scope = body.range.utf16Range
            let nested = Region(scope: scope, through: scope.upperBound)
            let names = Self.lexicalNames(in: body)
            var values = Dictionary(uniqueKeysWithValues: names.locals.map { ($0, State.unbound) })
            if classPath.isEmpty {
                // A closure reads a captured name when it runs, so only a name bound once, before the closure, keeps
                // its outer binding; the closure's bindings hide every other one.
                let start = node.range.start.utf16Offset
                for name in state.keys where values[name] == nil && !names.globals.contains(name) {
                    if let sites = enclosingWrites.last, Self.isStable(sites[name], before: start) {
                        continue
                    }
                    values[name] = .unknown
                }
            }
            for name in names.nonlocals {
                values[name] = state[name] ?? .unknown
            }
            var parameterNames: Set<String> = []
            let parameters = definition.firstChild(fieldName: "parameters")?.children.filter(\.isNamed) ?? []
            for parameter in parameters {
                let target = parameter.firstChild(fieldName: "name")
                    ?? parameter.children.first(where: { $0.kind == "identifier" }) ?? parameter
                for name in Self.pattern(target) {
                    parameterNames.insert(name)
                    values[name] = parameter.firstChild(fieldName: "type").map { .type(Self.annotationHint($0)) }
                        ?? (binding(name, at: scope.lowerBound) == nil ? .variable : .unknown)
                }
            }
            record(values, from: scope.lowerBound, in: nested)
            enclosingWrites.append(Self.writeSites(in: body, parameters: parameterNames))
            globalNames.append(names.globals)
            visit(body, in: nested, state: &values)
            globalNames.removeLast()
            enclosingWrites.removeLast()
        }
        recordDefinitionBinding(node, definition: definition, in: region, state: &state)
    }

    private mutating func recordDefinitionBinding(
        _ node: SyntaxNode, definition: SyntaxNode, in region: Region, state: inout Bindings
    ) {
        if let name = definition.firstChild(fieldName: "name")?.text {
            let value: State = if definition.kind == "class_definition" {
                if classPath.isEmpty {
                    .localClass(PythonModuleClass(path: path, offset: definition.range.start.utf16Offset))
                } else {
                    .classObject((classPath + [name]).joined(separator: "."))
                }
            } else if node.kind == "function_definition" {
                .callable(
                    namespace.callable(at: definition.range.start.utf16Offset) ?? PythonCallableEffects(
                        kind: definition.children.contains { $0.kind == "async" } ? .coroutine : .synchronous,
                        writes: []
                    ),
                    result: definition.firstChild(fieldName: "return_type").map(Self.annotationHint)
                )
            } else {
                .unknown
            }
            apply([name: value], from: node.range.end.utf16Offset, in: region, to: &state)
        }
    }

    private mutating func visitComprehension(_ node: SyntaxNode, in region: Region, state: inout [String: State]) {
        guard let body = node.firstChild(fieldName: "body") else { return }
        let bounds = node.range.utf16Range
        let inner = Region(scope: bounds, through: bounds.upperBound)
        var values: [String: State] = [:]
        for clause in node.children where clause.id != body.id && clause.isNamed {
            if let target = clause.firstChild(fieldName: "left"), let source = clause.firstChild(fieldName: "right") {
                visit(source, in: inner, state: &values)
                let element = target.kind == "identifier" ? valueHint(source).iteration?.first.flatMap(\.self) : nil
                let updates = Dictionary(uniqueKeysWithValues: Set(Self.pattern(target)).map { name in
                    (
                        name,
                        element.map { State.type(ReceiverTypeHint(type: $0)) }
                            ?? (binding(name, at: source.range.start.utf16Offset) == nil ? .variable : .unknown)
                    )
                })
                apply(updates, from: source.range.end.utf16Offset, in: inner, to: &values)
                record(updates, from: body.range.start.utf16Offset, in: inner.ending(at: body.range.end.utf16Offset))
            } else {
                visit(clause, in: inner, state: &values)
            }
        }
        visit(body, in: inner.ending(at: body.range.end.utf16Offset), state: &values)
        let writes = Self.lexicalNames(in: node).writes
        apply(
            Dictionary(uniqueKeysWithValues: writes.map { ($0, State.unknown) }),
            from: bounds.upperBound,
            in: region,
            to: &state
        )
    }

    mutating func merge(
        _ branches: [[String: State]], at offset: Int, in region: Region, into state: inout [String: State]
    ) {
        apply(joinedBranches(branches, in: state), from: offset, in: region, to: &state)
    }

    func joinedBranches(_ branches: [Bindings], in state: Bindings) -> Bindings {
        let names = Set(branches.flatMap(\.keys))
        return Dictionary(uniqueKeysWithValues: names.map { name in
            (name, Self.joined(Set(branches.map { $0[name] ?? state[name] ?? .unknown })))
        })
    }

    private static func joined(_ states: Set<State>) -> State {
        if states.count == 1, let value = states.first {
            return value
        }
        let packages = states.compactMap { state -> Set<String>? in
            if case let .imported(.package(paths)) = state {
                return paths
            }
            return nil
        }
        guard packages.count == states.count, let initial = packages.first else { return .unknown }
        let shared = packages.dropFirst().reduce(initial) { $0.intersection($1) }
        return shared.isEmpty ? .unknown : .imported(.package(shared))
    }
}
