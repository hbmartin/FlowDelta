/// The module and declaration named by a lexical Python import.
package struct PythonReceiverImport: Hashable, Sendable {
    let module: String
    let typePath: [String]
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
    private enum State: Hashable {
        case unbound, unknown, variable
        case type(ReceiverTypeHint)
        case imported(module: String, member: String?, prefix: [String])
    }

    private struct Region {
        let scope: Range<Int>
        let through: Int

        func ending(at offset: Int) -> Self {
            Self(scope: scope, through: offset)
        }
    }

    var bindings: [String: [MemberReceiverBindings.Binding]] = [:]

    init(entity: SourceEntity, annotations: [(String, ReceiverTypeHint)]) {
        let body = entity.body
        let scope = body.range.utf16Range
        let region = Region(scope: scope, through: scope.upperBound)
        var state: [String: State] = [:]
        if MemberDeclarations.isCallable(entity.kind) {
            for name in Self.lexicalNames(in: body).locals {
                state[name] = .unbound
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
        guard let origin = local.pythonImport else { return ReceiverTypeHint() }
        let tail = Array(parts.dropFirst())
        if let member = origin.member {
            if tail.isEmpty {
                return ReceiverTypeHint(pythonImport: PythonReceiverImport(module: origin.module, typePath: [member]))
            }
            let separator = origin.module.hasSuffix(".") ? "" : "."
            let module = origin.module + separator + member
            return ReceiverTypeHint(pythonImport: PythonReceiverImport(module: module, typePath: tail))
        }
        guard tail.starts(with: origin.prefix), tail.count > origin.prefix.count else { return ReceiverTypeHint() }
        let path = Array(tail.dropFirst(origin.prefix.count))
        return ReceiverTypeHint(pythonImport: PythonReceiverImport(module: origin.module, typePath: path))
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
            switch value {
            case .unbound, .unknown, .variable:
                hint = ReceiverTypeHint()
                evidence = value == .variable ? .variable : .known
                imported = nil
            case let .type(type):
                hint = type
                evidence = .known
                imported = nil
            case let .imported(module, member, prefix):
                hint = ReceiverTypeHint()
                evidence = .known
                imported = .init(module: module, member: member, prefix: prefix)
            }
            MemberReceiverBindings.addBinding(
                name,
                hint: hint,
                evidence: evidence,
                in: start ..< region.through,
                scriptScope: region.scope,
                pythonImport: imported,
                into: &bindings
            )
        }
    }

    private mutating func apply(
        _ updates: [String: State], from start: Int, in region: Region, to state: inout [String: State]
    ) {
        state.merge(updates, uniquingKeysWith: { _, new in new })
        record(updates, from: start, in: region)
    }

    private mutating func visit(_ node: SyntaxNode, in region: Region, state: inout [String: State]) {
        let definition = PythonEvaluatedExpressions.declaration(in: node)
        switch definition.kind {
        case "function_definition", "lambda", "class_definition":
            visitDefinition(node, definition: definition, in: region, state: &state)
        case "if_statement":
            visitIf(node, in: region, state: &state)
        case "for_statement", "while_statement":
            visitLoop(node, in: region, state: &state)
        case "try_statement", "match_statement", "with_statement":
            visitUncertain(node, in: region, state: &state)
        case "import_statement", "import_from_statement":
            apply(Self.imports(in: node), from: node.range.end.utf16Offset, in: region, to: &state)
        case let kind where Self.comprehensions.contains(kind):
            visitComprehension(node, in: region, state: &state)
        default:
            for child in node.children where child.isNamed {
                visit(child, in: region, state: &state)
            }
            let names = Self.targets(of: node)
            if !names.isEmpty {
                let hint = assignmentHint(of: node)
                let value: State = hint == ReceiverTypeHint() ? .unknown : .type(hint)
                let updates = Dictionary(uniqueKeysWithValues: Set(names).map { ($0, value) })
                apply(updates, from: node.range.end.utf16Offset, in: region, to: &state)
            }
        }
    }

    private func assignmentHint(of node: SyntaxNode) -> ReceiverTypeHint {
        guard node.kind == "assignment", node.firstChild(fieldName: "left")?.kind == "identifier" else {
            return ReceiverTypeHint()
        }
        if let annotation = node.firstChild(fieldName: "type") {
            return Self.annotationHint(annotation)
        }
        return valueHint(node.firstChild(fieldName: "right"))
    }

    private func valueHint(_ node: SyntaxNode?) -> ReceiverTypeHint {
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
            let locals = Self.lexicalNames(in: body).locals
            var values = Dictionary(uniqueKeysWithValues: locals.map { ($0, State.unbound) })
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
            apply([name: .unknown], from: node.range.end.utf16Offset, in: region, to: &state)
        }
    }

    private mutating func visitIf(_ node: SyntaxNode, in region: Region, state: inout [String: State]) {
        var branches: [[String: State]] = []
        var fallthroughState = state
        for clause in [node] + node.children.filter({ $0.fieldName == "alternative" }) {
            if let condition = clause.firstChild(fieldName: "condition") {
                visit(condition, in: region.ending(at: node.range.end.utf16Offset), state: &fallthroughState)
            }
            guard let body = clause.firstChild(fieldName: "consequence") ?? clause.firstChild(fieldName: "body")
            else { continue }
            var branch = fallthroughState
            let branchRegion = region.ending(at: body.range.end.utf16Offset)
            record(branch, from: body.range.start.utf16Offset, in: branchRegion)
            visit(body, in: branchRegion, state: &branch)
            branches.append(branch)
        }
        if !node.children.contains(where: { $0.kind == "else_clause" }) {
            branches.append(fallthroughState)
        }
        merge(branches, at: node.range.end.utf16Offset, in: region, into: &state)
    }

    private mutating func visitLoop(_ node: SyntaxNode, in region: Region, state: inout [String: State]) {
        guard let body = node.firstChild(fieldName: "body") else { return }
        let bodyRegion = region.ending(at: body.range.end.utf16Offset)
        let source = node.firstChild(fieldName: "right")
        if let source {
            visit(source, in: region, state: &state)
        }
        var loop = state
        let writes = Self.lexicalNames(in: body).writes
        for name in writes {
            loop[name] = .unknown
        }
        if let source, let target = node.firstChild(fieldName: "left") {
            let element = target.kind == "identifier" ? valueHint(source).iteration?.first.flatMap(\.self) : nil
            for name in Self.pattern(target) {
                loop[name] = element.map { .type(ReceiverTypeHint(type: $0)) }
                    ?? (state[name] == .unbound && !writes.contains(name)
                        ? .variable : .unknown)
            }
        } else if let condition = node.firstChild(fieldName: "condition") {
            let conditionRegion = region.ending(at: node.range.end.utf16Offset)
            record(loop, from: condition.range.start.utf16Offset, in: conditionRegion)
            visit(condition, in: conditionRegion, state: &loop)
        }
        record(loop, from: body.range.start.utf16Offset, in: bodyRegion)
        visit(body, in: bodyRegion, state: &loop)
        if let alternative = node.firstChild(fieldName: "alternative") {
            var branch = state
            let branchRegion = region.ending(at: alternative.range.end.utf16Offset)
            merge([state, loop], at: alternative.range.start.utf16Offset, in: branchRegion, into: &branch)
            visit(alternative, in: branchRegion, state: &branch)
            loop = branch
        }
        merge([state, loop], at: node.range.end.utf16Offset, in: region, into: &state)
    }

    private mutating func visitUncertain(_ node: SyntaxNode, in region: Region, state: inout [String: State]) {
        let writes = Self.lexicalNames(in: node).writes
        let updates = Dictionary(uniqueKeysWithValues: writes.map { ($0, State.unknown) })
        for child in node.children where child.isNamed {
            var branch = state
            let branchRegion = region.ending(at: child.range.end.utf16Offset)
            apply(updates, from: child.range.start.utf16Offset, in: branchRegion, to: &branch)
            visit(child, in: branchRegion, state: &branch)
        }
        apply(updates, from: node.range.end.utf16Offset, in: region, to: &state)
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

    private mutating func merge(
        _ branches: [[String: State]], at offset: Int, in region: Region, into state: inout [String: State]
    ) {
        let names = Set(branches.flatMap(\.keys))
        for name in names {
            let values = Set(branches.map { $0[name] ?? state[name] ?? .unknown })
            let value = values.count == 1 ? values.first ?? .unknown : .unknown
            if state[name] != value {
                apply([name: value], from: offset, in: region, to: &state)
            }
        }
    }

    private static func lexicalNames(in body: SyntaxNode) -> (locals: Set<String>, writes: Set<String>) {
        var writes: Set<String> = []
        var globals: Set<String> = []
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
            case "global_statement", "nonlocal_statement":
                globals.formUnion(node.children.filter { $0.kind == "identifier" }.map(\.text))
            case "import_statement", "import_from_statement":
                writes.formUnion(imports(in: definition).keys)
            default:
                writes.formUnion(targets(of: definition))
                pending.append(contentsOf: definition.children.filter(\.isNamed))
            }
        }
        return (writes.subtracting(globals), writes)
    }

    private static func targets(of node: SyntaxNode) -> [String] {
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

    private static func pattern(_ node: SyntaxNode) -> [String] {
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

    private static func imports(in node: SyntaxNode) -> [String: State] {
        let imports = MemberImports.moduleImports(in: node.text, language: .python)
        var bindings: [String: State] = [:]
        for statement in imports {
            for (local, original) in statement.names where local != "*" {
                bindings[local] = .imported(module: statement.module, member: original, prefix: [])
            }
            for local in statement.namespaces {
                let parts = local.split(separator: ".").map(String.init)
                guard let root = parts.first, bindings[root] == nil else { continue }
                bindings[root] = .imported(module: statement.module, member: nil, prefix: Array(parts.dropFirst()))
            }
        }
        return bindings
    }

    private static let comprehensions: Set<String> = [
        "list_comprehension", "dictionary_comprehension", "set_comprehension", "generator_expression"
    ]
}
