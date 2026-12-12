import Foundation
import SwiftTreeSitter

extension PythonPackageBindings {
    private mutating func readEvaluatedBindings(_ roots: [Node], text: String, conditional: Bool) {
        var pending = roots
        while let node = pending.popLast() {
            if node.nodeType == "named_expression", let name = spelling(node.child(byFieldName: "name"), in: text) {
                set(name, to: .unknown, conditional: conditional, at: NSMaxRange(node.range))
            }
            if node.nodeType == "lambda" {
                if let parameters = node.child(byFieldName: "parameters") {
                    pending.append(parameters)
                }
            } else {
                pending.append(contentsOf: children(node))
            }
        }
    }
}

extension PythonPackageBindings {
    private enum EvaluationScope {
        case module
        case packageDiscovery
        case classSuite(Int, conditionalEntry: Bool)
        case comprehension(Set<String>)

        var publishesModuleNames: Bool {
            switch self {
            case .module, .comprehension: true
            case .packageDiscovery, .classSuite: false
            }
        }

        var conditionalEntry: Bool {
            if case let .classSuite(_, conditional) = self {
                return conditional
            }
            return false
        }

        var comprehensionTargets: Set<String> {
            if case let .comprehension(names) = self {
                return names
            }
            return []
        }
    }

    private enum Step {
        case visit(Node, conditional: Bool, scope: EvaluationScope, executes: Bool)
        case publish(String, Binding, conditional: Bool, offset: Int, scope: EvaluationScope, deletes: Bool = false)
        case invalidate(Set<String>, offset: Int)
        case enterClass(Node, conditional: Bool)
        case leaveClass(Int)
        case enterManager(Node, withScope: Int, conditional: Bool, isAsync: Bool, scope: EvaluationScope)
        case leaveManagers(Int, offset: Int)
    }

    private struct ClassBinding {
        var declarations: Set<Int> = []
        var mayReadModule = true
    }

    private struct ClassSuite {
        var bindings: [String: ClassBinding] = [:]
        var globals: Set<String>
    }

    private struct Evaluation {
        var pending: [Step]
        var classes: [Int: ClassSuite] = [:]
        var managerExits: [Int: [Set<String>]] = [:]
    }

    mutating func read(_ statements: [Node], text: String, applyingEffects: Bool) {
        var work = Evaluation(pending: statements.reversed().map {
            .visit($0, conditional: false, scope: .module, executes: applyingEffects)
        })
        while let step = work.pending.popLast() {
            switch step {
            case let .visit(node, conditional, scope, executes):
                read(node, text: text, conditional: conditional, scope: scope, executes: executes, work: &work)
            case let .publish(name, value, conditional, offset, scope, deletes):
                publish(
                    name,
                    to: value,
                    conditional: conditional,
                    at: offset,
                    scope: scope,
                    deletes: deletes,
                    work: &work
                )
            case let .invalidate(names, offset):
                invalidateModuleNames(names, at: offset)
            case let .enterClass(body, conditional):
                let id = body.range.location
                work.classes[id] = ClassSuite(globals: classGlobals(in: body, text: text))
                work.pending += [
                    .leaveClass(id),
                    .visit(
                        body,
                        conditional: false,
                        scope: .classSuite(id, conditionalEntry: conditional),
                        executes: true
                    )
                ]
            case let .leaveClass(id):
                work.classes[id] = nil
            case let .enterManager(item, withScope, conditional, isAsync, scope):
                enterManager(
                    item,
                    withScope: withScope,
                    conditional: conditional,
                    isAsync: isAsync,
                    scope: scope,
                    text: text,
                    work: &work
                )
            case let .leaveManagers(id, offset):
                for names in (work.managerExits.removeValue(forKey: id) ?? []).reversed() {
                    invalidateModuleNames(names, at: offset)
                }
            }
        }
    }

    private mutating func invalidateModuleNames(_ names: Set<String>, at offset: Int) {
        for name in names.sorted() {
            // A summary only proves that this name may be rebound, regardless of whether the call was conditional.
            set(name, to: .unknown, conditional: true, at: offset)
        }
    }

    private mutating func publish(
        _ name: String,
        to value: Binding,
        conditional: Bool,
        at offset: Int,
        scope: EvaluationScope,
        deletes: Bool = false,
        work: inout Evaluation
    ) {
        if case let .classSuite(id, _) = scope, var frame = work.classes[id], !frame.globals.contains(name) {
            var local = conditional ? frame.bindings[name] ?? ClassBinding() : ClassBinding(mayReadModule: false)
            if deletes {
                local.mayReadModule = true
            } else if case let .callable(declaration) = value {
                local.declarations.insert(declaration)
            }
            frame.bindings[name] = local
            work.classes[id] = frame
        } else {
            if case .packageDiscovery = scope {
                return
            }
            set(name, to: value, conditional: conditional || scope.conditionalEntry, at: offset)
        }
    }

    private mutating func read(
        _ node: Node, text: String, conditional: Bool, scope: EvaluationScope, executes: Bool, work: inout Evaluation
    ) {
        if node.hasError || node.isMissing {
            // Only a broken module statement can reach here: an error makes every enclosing node broken too.
            let names = recoveredBindings(in: node, text: text)
            if !names.isEmpty {
                work.pending.append(.invalidate(names, offset: NSMaxRange(node.range)))
            }
            return
        }
        let declaration = node.child(byFieldName: "definition") ?? node
        switch declaration.nodeType {
        case "class_definition", "function_definition", "lambda":
            readDefinition(
                node,
                declaration: declaration,
                text: text,
                conditional: conditional,
                scope: scope,
                executes: executes,
                pending: &work.pending
            )
        case "import_statement", "import_from_statement":
            readImport(
                node,
                text: text,
                conditional: conditional || scope.conditionalEntry,
                publishesNames: scope.publishesModuleNames
            )
            if case .classSuite = scope {
                for name in importedNames(of: node, text: text).sorted() {
                    publish(
                        name,
                        to: .unknown,
                        conditional: conditional,
                        at: NSMaxRange(node.range),
                        scope: scope,
                        work: &work
                    )
                }
            }
        case "with_statement" where executes:
            readManagers(node, conditional: conditional, scope: scope, pending: &work.pending)
        case let kind? where PythonReceiverFlow.comprehensions.contains(kind):
            readComprehension(
                node,
                text: text,
                lazy: kind == "generator_expression",
                conditional: conditional,
                scope: scope,
                executes: executes,
                pending: &work.pending
            )
        default:
            let calls = executes ? moduleCallees(of: node, text: text, scope: scope, work: work) : []
            let writes = calls
                .reduce(into: Set<String>()) { $0.formUnion($1.writesByExecutionKind[.synchronous] ?? []) }
            if !writes.isEmpty {
                work.pending.append(.invalidate(writes, offset: NSMaxRange(node.range)))
            }
            let nested = conditional || Self.conditional.contains(node.nodeType ?? "")
            scheduleBindings(node, text: text, conditional: nested, scope: scope, work: &work)
            work.pending += children(node).reversed().map {
                .visit(
                    $0,
                    conditional: $0.nodeType == "finally_clause" ? conditional : nested,
                    scope: scope,
                    executes: executes
                )
            }
        }
    }

    private mutating func scheduleBindings(
        _ node: Node, text: String, conditional: Bool, scope: EvaluationScope, work: inout Evaluation
    ) {
        if case .packageDiscovery = scope {
            return
        }
        let writes = targets(in: node).flatMap { names(in: $0, text: text) }
        if node.nodeType == "for_statement" {
            let offset = node.child(byFieldName: "body").map(\.range.location) ?? NSMaxRange(node.range)
            for name in writes {
                publish(name, to: .unknown, conditional: conditional, at: offset, scope: scope, work: &work)
            }
        } else {
            work.pending += writes.map {
                .publish(
                    $0,
                    .unknown,
                    conditional: conditional,
                    offset: NSMaxRange(node.range),
                    scope: scope,
                    deletes: node.nodeType == "delete_statement"
                )
            }
        }
        if node.nodeType == "case_clause" {
            for pattern in children(node) where pattern.nodeType == "case_pattern" {
                for name in matchCaptures(in: pattern, text: text) {
                    publish(
                        name,
                        to: .unknown,
                        conditional: conditional,
                        at: NSMaxRange(pattern.range),
                        scope: scope,
                        work: &work
                    )
                }
            }
        }
    }

    private mutating func readDefinition(
        _ node: Node,
        declaration: Node,
        text: String,
        conditional: Bool,
        scope: EvaluationScope,
        executes: Bool,
        pending: inout [Step]
    ) {
        if case .packageDiscovery = scope {
            scheduleClassBody(declaration, conditional: conditional, executes: false, pending: &pending)
            return
        }
        let inputs = definitionInputs(of: node, declaration: declaration)
        if !executes {
            readEvaluatedBindings(inputs, text: text, conditional: conditional)
        }
        if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
            let value: Binding = declaration.nodeType == "class_definition"
                ? .nestedClass(offset: declaration.range.location) : .callable(offset: declaration.range.location)
            pending.append(.publish(
                name,
                value,
                conditional: conditional,
                offset: NSMaxRange(node.range),
                scope: scope
            ))
        }
        scheduleClassBody(
            declaration,
            conditional: conditional || scope.conditionalEntry,
            executes: executes,
            pending: &pending
        )
        if executes {
            pending += inputs.reversed().map { .visit($0, conditional: conditional, scope: scope, executes: true) }
        }
    }

    private func scheduleClassBody(_ declaration: Node, conditional: Bool, executes: Bool, pending: inout [Step]) {
        guard declaration.nodeType == "class_definition",
              let body = declaration.child(byFieldName: "body") else { return }
        if executes {
            pending.append(.enterClass(body, conditional: conditional))
        } else if isPackage {
            pending.append(.visit(body, conditional: conditional, scope: .packageDiscovery, executes: false))
        }
    }

    /// The names a statement the parser could not fully read may bind in its scope: the names it defines, the
    /// targets it assigns or imports outside nested scopes, and the names that error recovery leaves after `class`,
    /// `def`, `for` or `as`, or before an assignment operator.
    private func recoveredBindings(in statement: Node, text: String) -> Set<String> {
        var bound: Set<String> = []
        var pending = [statement]
        while let node = pending.popLast() {
            let kind = node.nodeType ?? ""
            if Self.definitionScopes.contains(kind) {
                if let name = spelling(node.child(byFieldName: "name"), in: text) {
                    bound.insert(name)
                }
                let body = node.child(byFieldName: "body")
                if kind == "class_definition", let body {
                    bound.formUnion(classGlobals(in: body, text: text))
                }
                // The body binds in its own scope; the rest runs where the definition does.
                pending += node.cursorChildren.filter { $0.isNamed && $0.id != body?.id }
                continue
            }
            if kind == "import_statement" || kind == "import_from_statement" {
                bound.formUnion(importedNames(of: node, text: text))
                continue
            }
            bound.formUnion(targets(in: node).flatMap { names(in: $0, text: text) })
            let parts = node.cursorChildren
            if kind == "ERROR" {
                for (index, part) in parts.enumerated() where part.childCount == 0 {
                    // Recovery can read a keyword as an identifier.
                    let token = spelling(part, in: text) ?? ""
                    if ["class", "def", "for", "as"].contains(token), parts.indices.contains(index + 1) {
                        bound.formUnion(names(in: parts[index + 1], text: text))
                    } else if Self.assignmentOperators.contains(token), index > 0 {
                        bound.formUnion(names(in: parts[index - 1], text: text))
                    }
                }
            }
            pending += parts.filter(\.isNamed)
        }
        return bound
    }

    private static let assignmentOperators: Set<String> = [
        "=", ":=", "+=", "-=", "*=", "/=", "//=", "%=", "**=", "@=", ">>=", "<<=", "&=", "^=", "|="
    ]

    private func classGlobals(in body: Node, text: String) -> Set<String> {
        var names: Set<String> = []
        var pending = [body]
        while let node = pending.popLast() {
            let declaration = node.child(byFieldName: "definition") ?? node
            if Self.definitionScopes.contains(declaration.nodeType ?? "") {
                continue
            }
            if node.nodeType == "global_statement" {
                names.formUnion(children(node).compactMap { spelling($0, in: text) })
            } else {
                pending += children(node)
            }
        }
        return names
    }

    private func readComprehension(
        _ node: Node,
        text: String,
        lazy: Bool,
        conditional: Bool,
        scope: EvaluationScope,
        executes: Bool,
        pending: inout [Step]
    ) {
        let parts = comprehensionReads(in: node, masked: scope.comprehensionTargets, text: text)
        pending += parts.reversed().map { part, targets, first in
            .visit(
                part,
                conditional: first ? conditional : true,
                scope: first ? scope : .comprehension(targets),
                executes: executes && (first || !lazy)
            )
        }
    }

    private func moduleCallees(
        of node: Node, text: String, scope: EvaluationScope, work: Evaluation
    ) -> [PythonCallableEffects] {
        guard node.nodeType == "call", let callee = node.child(byFieldName: "function"),
              callee.nodeType == "identifier", let name = spelling(callee, in: text),
              !scope.comprehensionTargets.contains(name)
        else { return [] }
        var candidates = possibleCallables[name] ?? []
        if case let .classSuite(id, _) = scope, let local = work.classes[id]?.bindings[name] {
            candidates = local.mayReadModule ? candidates.union(local.declarations) : local.declarations
        }
        return candidates.compactMap { definitions.callables[$0]?.effects }
    }

    private func readManagers(_ node: Node, conditional: Bool, scope: EvaluationScope, pending: inout [Step]) {
        guard let clause = children(node).first(where: { $0.nodeType == "with_clause" }),
              let body = node.child(byFieldName: "body")
        else { return }
        let id = node.range.location
        let isAsync = (0 ..< node.childCount).contains { node.child(at: $0)?.nodeType == "async" }
        pending += [
            .leaveManagers(id, offset: NSMaxRange(node.range)),
            .visit(body, conditional: true, scope: scope, executes: true)
        ]
        pending += children(clause).reversed().map {
            .enterManager($0, withScope: id, conditional: conditional, isAsync: isAsync, scope: scope)
        }
    }

    private func enterManager(
        _ item: Node,
        withScope: Int,
        conditional: Bool,
        isAsync: Bool,
        scope: EvaluationScope,
        text: String,
        work: inout Evaluation
    ) {
        guard let value = item.child(byFieldName: "value") else { return }
        let alias = value.child(byFieldName: "alias")
        let operand = alias == nil ? value : children(value).first ?? value
        let kind: PythonExecutionKind = isAsync ? .asyncGenerator : .generator
        let callees = moduleCallees(of: operand, text: text, scope: scope, work: work)
        let phases = callees.reduce(into: [PythonExecutionKind: Set<String>]()) { phases, callee in
            if callee.kind == kind, let writes = callee.managerWrites {
                phases.merge(writes) { $0.union($1) }
            }
        }
        if let exits = phases[.managerExit], !exits.isEmpty {
            work.managerExits[withScope, default: []].append(exits)
        }
        if let alias {
            work.pending.append(.visit(alias, conditional: true, scope: scope, executes: true))
        }
        if let entry = phases[.managerEnter], !entry.isEmpty {
            work.pending.append(.invalidate(entry, offset: NSMaxRange(operand.range)))
        }
        work.pending.append(.visit(operand, conditional: conditional, scope: scope, executes: true))
    }
}
