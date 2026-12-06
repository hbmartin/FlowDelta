/// The module and declaration named by a lexical Python import.
package struct PythonReceiverImport: Hashable, Sendable {
    let module: String
    let typePath: [String]
    package var classOnly = false
    var nestedIn: String?
}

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

    var bindings: [String: [MemberReceiverBindings.Binding]] = [:]
    var loops: [LoopExits] = []
    private var journal: [(name: String, previous: State?)] = []
    private var journalScopes: [Range<Int>] = []
    private var classPath: [String] = []

    init(entity: SourceEntity, annotations: [(String, ReceiverTypeHint)], captured: Set<String> = []) {
        let body = entity.body
        let scope = body.range.utf16Range
        let region = Region(scope: scope, through: scope.upperBound)
        var state: Bindings = [:]
        if entity.kind == .type {
            classPath = MemberIndex.typePath(of: entity)
        }
        if MemberDeclarations.isCallable(entity.kind) {
            let names = Self.lexicalNames(in: body)
            for name in captured.subtracting(names.globals) {
                state[name] = .unknown
            }
            for name in names.locals {
                state[name] = .unbound
            }
            for name in names.nonlocals {
                state[name] = .unknown
            }
        }
        let typed = Dictionary(annotations, uniquingKeysWith: { _, last in last })
        for name in Set(entity.parameterNames ?? []).union(typed.keys) {
            state[name] = typed[name].map(State.type) ?? .variable
        }
        record(state, from: scope.lowerBound, in: region)
        visit(body, in: region, state: &state)
    }

    func constructor(_ type: String, at offset: Int) -> ReceiverTypeHint {
        Self.constructor(type, binding: { binding($0, at: offset) })
    }

    static func constructor(
        _ type: String, binding: (String) -> MemberReceiverBindings.Binding?
    ) -> ReceiverTypeHint {
        let parts = type.split(separator: ".").map(String.init)
        guard let root = parts.first else { return ReceiverTypeHint() }
        guard let local = binding(root) else {
            return parts.last?.first?.isUppercase == true ? ReceiverTypeHint(type: type) : ReceiverTypeHint()
        }
        if let type = local.pythonClassObject, parts.count == 1 {
            return ReceiverTypeHint(type: type)
        }
        guard let origin = local.pythonImport else { return ReceiverTypeHint() }
        let tail = Array(parts.dropFirst())
        let imported: PythonReceiverImport
        switch origin {
        case let .symbol(module, member):
            if tail.isEmpty {
                imported = PythonReceiverImport(module: module, typePath: [member])
            } else {
                let separator = module.hasSuffix(".") ? "" : "."
                imported = PythonReceiverImport(
                    module: module + separator + member,
                    typePath: tail,
                    nestedIn: module
                )
            }
        case let .namespace(module):
            guard !tail.isEmpty else { return ReceiverTypeHint() }
            imported = PythonReceiverImport(module: module, typePath: tail)
        case let .package(modules):
            let path = parts.joined(separator: ".")
            guard !modules.contains(path),
                  let module = modules.filter({ path.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count })
            else { return ReceiverTypeHint() }
            let symbol = path.dropFirst(module.count + 1).split(separator: ".").map(String.init)
            imported = PythonReceiverImport(module: module, typePath: symbol)
        }
        return ReceiverTypeHint(pythonImport: imported)
    }

    private func binding(_ name: String, at offset: Int) -> MemberReceiverBindings.Binding? {
        MemberReceiverBindings.lexicalBinding(in: bindings[name] ?? [], at: offset)
    }

    private mutating func record(_ updates: [String: State], from start: Int, in region: Region) {
        guard start < region.through else { return }
        for (name, value) in updates {
            let hint: ReceiverTypeHint
            let evidence: MemberReceiverBindings.Evidence
            let imported: MemberReceiverBindings.PythonImportBinding?
            var classObject: String?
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
        for entry in journal[checkpoint...].reversed() {
            state[entry.name] = entry.previous
        }
        journal.removeSubrange(checkpoint...)
        journalScopes.removeLast()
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
        case "for_statement", "while_statement":
            return visitLoop(node, in: region, state: &state)
        case "break_statement", "continue_statement":
            recordLoopExit(breaking: node.kind == "break_statement", in: region, state: state)
            return false
        case "return_statement", "raise_statement":
            for child in node.children where child.isNamed {
                visit(child, in: region, state: &state)
            }
            return false
        case "match_statement":
            return visitMatch(node, in: region, state: &state)
        case "try_statement", "with_statement":
            return visitProtectedSuite(node, in: region, state: &state)
        case "import_statement", "import_from_statement":
            apply(Self.imports(in: node, after: state), from: node.range.end.utf16Offset, in: region, to: &state)
        case let kind where Self.comprehensions.contains(kind):
            visitComprehension(node, in: region, state: &state)
        default:
            return visitChildrenAndWrites(of: node, in: region, state: &state)
        }
        return true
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
            if !visit(child, in: region, state: &state) {
                return false
            }
        }
        let names = Set(Self.targets(of: node))
        if !names.isEmpty {
            let hint = assignmentHint(of: node)
            let function = node.firstChild(fieldName: "right")?.firstChild(fieldName: "function")
            let typeSpelling = function?.text.split(separator: ".").last?.first?.isUppercase == true
            let canGuess = ["assignment", "as_pattern"].contains(node.kind)
                && node.firstChild(fieldName: "type") == nil && !typeSpelling
            let updates = Dictionary(uniqueKeysWithValues: names.map { name -> (String, State) in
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

    private init(classPath: [String]) {
        self.classPath = classPath
    }

    /// Replay the finalizer on one incoming path without publishing path-specific bindings at its source offsets.
    func finalizerTransfer(
        _ node: SyntaxNode, in region: Region, startingWith updates: Bindings, state: Bindings
    ) -> Bindings? {
        let names = Set(MemberDeclarations.leaves(of: node).filter { $0.kind == "identifier" }.map(\.text))
        var input = names.reduce(into: Bindings()) { selected, name in
            selected[name] = updates[name] ?? state[name]
        }
        var isolated = Self(classPath: classPath)
        isolated.record(input, from: node.range.start.utf16Offset, in: region)
        guard let result = isolated.evaluate(node, in: region, state: &input) else { return nil }
        return updates.merging(result) { _, last in last }
    }

    func valueHint(_ node: SyntaxNode?) -> ReceiverTypeHint {
        guard let node else { return ReceiverTypeHint() }
        if node.kind == "identifier" {
            return binding(node.text, at: node.range.start.utf16Offset)?.hint ?? ReceiverTypeHint()
        }
        if node.kind == "call", let function = node.firstChild(fieldName: "function"),
           let type = MemberReceiverBindings.typeName(MemberDeclarations.leaves(of: function).map(\.text))
        {
            return constructor(type, at: function.range.start.utf16Offset)
        }
        return MemberReceiverBindings.inferredLiteral(node, language: .python) { root in
            binding(root.text, at: root.range.start.utf16Offset) != nil
        }
    }

    private static func annotationHint(_ annotation: SyntaxNode) -> ReceiverTypeHint {
        ReceiverTypeHint.read(MemberDeclarations.leaves(of: annotation).map(\.text), language: .python)
    }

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
                for name in state.keys where values[name] == nil && !names.globals.contains(name) {
                    values[name] = .unknown
                }
            }
            for name in names.nonlocals {
                values[name] = state[name] ?? .unknown
            }
            let parameters = definition.firstChild(fieldName: "parameters")?.children.filter(\.isNamed) ?? []
            for parameter in parameters {
                let target = parameter.firstChild(fieldName: "name")
                    ?? parameter.children.first(where: { $0.kind == "identifier" }) ?? parameter
                for name in Self.pattern(target) {
                    values[name] = parameter.firstChild(fieldName: "type").map { .type(Self.annotationHint($0)) }
                        ?? (binding(name, at: scope.lowerBound) == nil ? .variable : .unknown)
                }
            }
            record(values, from: scope.lowerBound, in: nested)
            visit(body, in: nested, state: &values)
        }
        if let name = definition.firstChild(fieldName: "name")?.text {
            let value = definition.kind == "class_definition" && !classPath.isEmpty
                ? State.classObject((classPath + [name]).joined(separator: ".")) : .unknown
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

extension PythonReceiverFlow {
    enum State: Hashable {
        case unbound, unknown, variable
        case type(ReceiverTypeHint)
        case classObject(String)
        case imported(MemberReceiverBindings.PythonImportBinding)
    }

    typealias Bindings = [String: State]

    static func lexicalNames(in body: SyntaxNode)
        -> (locals: Set<String>, nonlocals: Set<String>, globals: Set<String>, writes: Set<String>)
    {
        var writes: Set<String> = []
        var globals: Set<String> = []
        var nonlocals: Set<String> = []
        var pending = [body]
        while let node = pending.popLast() {
            let definition = PythonEvaluatedExpressions.declaration(in: node)
            switch definition.kind {
            case "function_definition", "lambda", "class_definition":
                if let name = definition.firstChild(fieldName: "name") {
                    writes.insert(name.text)
                }
                pending.append(contentsOf: PythonEvaluatedExpressions.beforeBody(of: node))
                if let base = definition.firstChild(fieldName: "superclasses") {
                    pending.append(base)
                }
            case "global_statement":
                globals.formUnion(node.children.filter { $0.kind == "identifier" }.map(\.text))
            case "nonlocal_statement":
                nonlocals.formUnion(node.children.filter { $0.kind == "identifier" }.map(\.text))
            case "import_statement", "import_from_statement":
                writes.formUnion(imports(in: definition).keys)
            case "except_clause", "except_group_clause":
                writes.formUnion(exceptionAliases(in: node))
                pending.append(contentsOf: node.children.filter(\.isNamed))
            case "case_clause":
                writes.formUnion(node.children.filter { $0.kind == "case_pattern" }.flatMap(matchCaptures))
                pending.append(contentsOf: definition.children.filter(\.isNamed))
            default:
                writes.formUnion(targets(of: definition))
                pending.append(contentsOf: definition.children.filter(\.isNamed))
            }
        }
        return (writes.subtracting(globals).subtracting(nonlocals), nonlocals, globals, writes)
    }

    static func matchCaptures(_ node: SyntaxNode) -> [String] {
        switch node.kind {
        case "dotted_name":
            node.children.filter(\.isNamed).count == 1 && node.text != "_" ? [node.text] : []
        case "case_pattern", "list_pattern", "tuple_pattern", "union_pattern", "as_pattern", "splat_pattern":
            node.children.filter(\.isNamed).flatMap(matchCaptures)
        case "class_pattern":
            node.children.filter(\.isNamed).dropFirst().flatMap(matchCaptures)
        case "dict_pattern":
            node.children.filter { $0.fieldName == "value" || $0.kind == "splat_pattern" }.flatMap(matchCaptures)
        case "keyword_pattern":
            node.children.filter(\.isNamed).dropFirst().flatMap(matchCaptures)
        case "identifier":
            node.text == "_" ? [] : [node.text]
        default:
            []
        }
    }

    static func targets(of node: SyntaxNode) -> [String] {
        switch node.kind {
        case "assignment", "augmented_assignment", "for_statement":
            node.firstChild(fieldName: "left").map(pattern) ?? []
        case "named_expression", "as_pattern":
            (node.firstChild(fieldName: "name") ?? node.firstChild(fieldName: "alias")).map(pattern) ?? []
        case "delete_statement":
            node.children.flatMap(pattern)
        default:
            []
        }
    }

    static func pattern(_ node: SyntaxNode) -> [String] {
        if node.kind == "identifier" {
            return [node.text]
        }
        let patterns = [
            "pattern_list",
            "tuple_pattern",
            "list_pattern",
            "list_splat_pattern",
            "tuple",
            "list",
            "expression_list",
            "dictionary_splat_pattern",
            "as_pattern_target"
        ]
        return patterns.contains(node.kind) ? node.children.filter(\.isNamed).flatMap(pattern) : []
    }

    static func imports(in node: SyntaxNode, after state: Bindings = [:]) -> Bindings {
        if node.kind == "import_statement" {
            return packageImports(in: node, after: state)
        }
        var bindings: Bindings = [:]
        for statement in MemberImports.moduleImports(in: node.text, language: .python) {
            for (local, original) in statement.names where local != "*" {
                bindings[local] = .imported(.symbol(module: statement.module, member: original))
            }
        }
        return bindings
    }

    static func packageImports(in node: SyntaxNode, after state: Bindings) -> Bindings {
        var bindings: Bindings = [:]
        for child in node.children where child.fieldName == "name" {
            if let alias = child.firstChild(fieldName: "alias"), let name = child.firstChild(fieldName: "name") {
                bindings[alias.text] = .imported(.namespace(MemberDeclarations.leaves(of: name).map(\.text).joined()))
                continue
            }
            let name = MemberDeclarations.leaves(of: child).map(\.text).joined()
            let parts = name.split(separator: ".")
            guard let root = parts.first.map(String.init) else { continue }
            let prefixes = Set((1 ... parts.count).map { parts.prefix($0).joined(separator: ".") })
            if case let .imported(.package(loaded)) = bindings[root] ?? state[root] {
                bindings[root] = .imported(.package(loaded.union(prefixes)))
            } else {
                bindings[root] = .imported(.package(prefixes))
            }
        }
        return bindings
    }

    static let comprehensions: Set<String> = [
        "list_comprehension", "dictionary_comprehension", "set_comprehension", "generator_expression"
    ]
}
