import SwiftTreeSitter

extension ScriptCommonJSAssignments {
    private struct ScopeKey: Hashable {
        let offset: Int
        let length: Int
        let kind: String?

        init(_ node: Node) {
            offset = node.range.location
            length = node.range.length
            kind = node.nodeType
        }
    }

    private struct BindingWrite {
        let site: Node
        let inCallable: Bool

        var end: Int {
            site.range.location + site.range.length
        }
    }

    final class Scopes {
        let root: Node
        let syntax: ScriptModuleSyntax
        private let isModule: Bool
        private var bound: [ScopeKey: Set<String>] = [:]
        private var locals: [ScopeKey: [String: [Node]]] = [:]
        private var hoists: [ScopeKey: Set<String>] = [:]
        private var assigned: [ScopeKey: Set<String>] = [:]
        private var annexFunctions: [ScopeKey: Set<String>] = [:]
        private var strictBodies: [ScopeKey: Bool] = [:]
        private lazy var references = identifierReferences()
        private lazy var rootWrites = bindingWrites(in: root)

        init(root: Node, syntax: ScriptModuleSyntax, isModule: Bool) {
            self.root = root
            self.syntax = syntax
            self.isModule = isModule
        }

        func bindings(in scope: Node) -> Set<String> {
            let key = ScopeKey(scope)
            if let names = bound[key] {
                return names
            }
            let names: Set<String>
            switch scope.nodeType {
            case "program", "statement_block":
                names = Set(declarations(in: scope).keys)
            case "catch_clause", "for_statement", "for_in_statement", "switch_body":
                names = blockBindings(in: scope, using: syntax)
            default:
                return []
            }
            bound[key] = names
            return names
        }

        func declarations(in scope: Node) -> [String: [Node]] {
            let key = ScopeKey(scope)
            if let declarations = locals[key] {
                return declarations
            }
            var declarations: [String: [Node]] = [:]
            for child in syntax.namedChildren(of: scope) {
                for name in Set(lexicalBindings(in: child, using: syntax)) {
                    declarations[name, default: []].append(child)
                }
            }
            locals[key] = declarations
            return declarations
        }

        func hoisted(in scope: Node) -> Set<String> {
            let key = ScopeKey(scope)
            if let names = hoists[key] {
                return names
            }
            let names = hoistedBindings(in: scope, using: syntax)
            hoists[key] = names
            return names
        }

        func writes(in scope: Node) -> Set<String> {
            let key = ScopeKey(scope)
            if let names = assigned[key] {
                return names
            }
            let names = Set(bindingWrites(in: scope).keys)
            assigned[key] = names
            return names
        }

        func lexicalShadows(at node: Node) -> Set<String> {
            var shadowed: Set<String> = []
            var parent = node.parent
            while let scope = parent, scope.nodeType != "program" {
                shadowed.formUnion(bindings(in: scope))
                if Self.isCallable(scope) {
                    let parameters = scope.child(byFieldName: "parameters").map(syntax.namedChildren(of:))
                        ?? scope.child(byFieldName: "parameter").map { [$0] } ?? []
                    shadowed.formUnion(parameters.flatMap(syntax.bindingNames))
                    if let name = syntax.name(scope.child(byFieldName: "name")) {
                        shadowed.insert(name)
                    }
                    if let body = scope.child(byFieldName: "body"), Self.contains(body, node) {
                        shadowed.formUnion(hoisted(in: body))
                    }
                }
                parent = scope.parent
            }
            return shadowed
        }

        func hasOriginalParameter(
            _ name: String, at reference: Node, in body: Node, formals: [Node], actuals: [Node]
        ) -> Bool {
            guard bindingScope(name, at: reference) == ScopeKey(body),
                  declarations(in: body)[name] == nil,
                  !mayRebindFunction(name, at: reference, declaredIn: body),
                  !defaultsMayRebind(name, in: body, formals: formals, actuals: actuals)
            else { return false }
            // A nested callable's spelling comes before or after its actual invocation independently.
            return bindingWrites(in: body)[name]?.contains {
                $0.end <= reference.range.location || containingCallable(of: $0.site) != body.parent
            } != true
        }

        private func defaultsMayRebind(_ name: String, in body: Node, formals: [Node], actuals: [Node]) -> Bool {
            let spread = actuals.firstIndex { $0.nodeType == "spread_element" } ?? actuals.count
            let scope = ScopeKey(body)
            for (index, formal) in formals.enumerated() {
                let supplied = index < spread ? actuals[index] : nil
                let initialized = supplied.map(isDefinedArgument) == true
                var pending = syntax.namedChildren(of: formal)
                while let part = pending.popLast() {
                    if part == formal.child(byFieldName: "right") || part == formal.child(byFieldName: "value"),
                       initialized
                    {
                        continue
                    }
                    if let target = writtenTarget(in: part), syntax.bindingNames(target).contains(name),
                       bindingScope(name, at: target) == scope
                    {
                        return true
                    }
                    pending.append(contentsOf: syntax.namedChildren(of: part))
                }
            }
            return false
        }

        private func isDefinedArgument(_ node: Node) -> Bool {
            var value = node
            while value.nodeType == "parenthesized_expression", let operand = syntax.namedChildren(of: value).first {
                value = operand
            }
            switch value.nodeType {
            case "null", "number", "string", "true", "false", "regex", "template_string", "object", "array",
                 "function_expression", "arrow_function", "generator_function", "class", "new_expression":
                return true
            default:
                return false
            }
        }

        func mayRebindFunction(_ name: String, at node: Node, declaredIn scope: Node?) -> Bool {
            var parent = node.parent
            var body = root
            while let current = parent {
                if Self.isCallable(current), let callableBody = current.child(byFieldName: "body") {
                    body = callableBody
                    break
                }
                parent = current.parent
            }
            let key = ScopeKey(body)
            guard scope == nil || scope.map(ScopeKey.init) == key, !isStrict(body) else { return false }
            if let names = annexFunctions[key] {
                return names.contains(name)
            }
            var names: Set<String> = []
            var pending = syntax.namedChildren(of: body).map { ($0, false) }
            while let (child, nested) = pending.popLast() {
                if nested, child.nodeType == "function_declaration",
                   !syntax.children(of: child).contains(where: { $0.nodeType == "async" }),
                   let name = syntax.name(child.child(byFieldName: "name")),
                   !hasInterveningBinding(name, for: child, in: body)
                {
                    names.insert(name)
                }
                if !opaqueNodes.contains(child.nodeType ?? "") {
                    pending.append(contentsOf: syntax.namedChildren(of: child).map { ($0, true) })
                }
            }
            annexFunctions[key] = names
            return names.contains(name)
        }

        private func hasInterveningBinding(_ name: String, for declaration: Node, in body: Node) -> Bool {
            let parent = declaration.parent
            // A switch case's direct declarations belong to the switch body.
            let inSwitch = parent?.nodeType == "switch_case" || parent?.nodeType == "switch_default"
            var current = inSwitch ? parent?.parent?.parent : parent?.parent
            let boundary = ScopeKey(body)
            while let scope = current, ScopeKey(scope) != boundary {
                // Annex B permits replacing the outer binding across a simple catch parameter.
                let simpleCatch = scope.nodeType == "catch_clause"
                    && scope.child(byFieldName: "parameter")?.nodeType == "identifier"
                if !simpleCatch, bindings(in: scope).contains(name) {
                    return true
                }
                current = scope.parent
            }
            return false
        }

        func rootCallableInitializer(_ name: String, before reference: Node) -> Node? {
            let initializers = (rootWrites[name] ?? []).filter { write in
                write.end <= reference.range.location && write.site.nodeType == "variable_declarator"
                    && write.site.parent?.parent?.nodeType == "program"
                    && write.site.child(byFieldName: "name")?.nodeType == "identifier"
                    && ["arrow_function", "function_expression"].contains(
                        write.site.child(byFieldName: "value")?.nodeType ?? ""
                    )
            }
            return initializers.count == 1 ? initializers.first?.site : nil
        }

        func mayWriteRootBinding(_ name: String, before reference: Node, excluding initializer: Node?) -> Bool {
            // The position of a write inside a callable does not give its execution order.
            let atFileScope = !isInsideCallable(reference)
            let initializerKey = initializer.map(ScopeKey.init)
            return rootWrites[name]?.contains { write in
                ScopeKey(write.site) != initializerKey
                    && (!atFileScope || write.inCallable || write.end <= reference.range.location)
            } == true
        }

        private func isInsideCallable(_ node: Node) -> Bool {
            containingCallable(of: node) != nil
        }

        private func containingCallable(of node: Node) -> Node? {
            var parent = node.parent
            while let current = parent {
                if Self.isCallable(current) {
                    return current
                }
                parent = current.parent
            }
            return nil
        }

        private func bindingWrites(in scope: Node) -> [String: [BindingWrite]] {
            let scopeKey = ScopeKey(scope)
            var pending = syntax.namedChildren(of: scope)
            var writes: [String: [BindingWrite]] = [:]
            while let node = pending.popLast() {
                pending.append(contentsOf: syntax.namedChildren(of: node))
                guard let target = writtenTarget(in: node) else { continue }
                for name in syntax.bindingNames(target) where bindingScope(name, at: target) == scopeKey {
                    writes[name, default: []].append(BindingWrite(site: node, inCallable: isInsideCallable(node)))
                }
            }
            return writes
        }

        private func bindingScope(_ name: String, at target: Node) -> ScopeKey {
            var parent = target.parent
            while let current = parent, current.nodeType != "program" {
                if bindings(in: current).contains(name) {
                    return ScopeKey(current)
                }
                if Self.isCallable(current), let body = current.child(byFieldName: "body") {
                    let parameters = current.child(byFieldName: "parameters").map(syntax.namedChildren(of:))
                        ?? current.child(byFieldName: "parameter").map { [$0] } ?? []
                    let insideBody = Self.contains(body, target)
                    if parameters.flatMap(syntax.bindingNames).contains(name)
                        || insideBody && hoisted(in: body).contains(name)
                    {
                        return ScopeKey(body)
                    }
                }
                if ["class", "function_expression", "generator_function"].contains(current.nodeType ?? ""),
                   syntax.name(current.child(byFieldName: "name")) == name
                {
                    return ScopeKey(current)
                }
                parent = current.parent
            }
            return ScopeKey(root)
        }

        static func contains(_ scope: Node, _ node: Node) -> Bool {
            scope.range.location <= node.range.location && node.range.upperBound <= scope.range.upperBound
        }

        private func isStrict(_ body: Node) -> Bool {
            let key = ScopeKey(body)
            if let cached = strictBodies[key] {
                return cached
            }
            var strict = isModule
            let statements = syntax.namedChildren(of: body)
            let prologue = body.nodeType == "program" && statements.first?.nodeType == "hash_bang_line"
                ? statements.dropFirst() : statements[...]
            for statement in prologue {
                guard statement.nodeType == "expression_statement",
                      let string = syntax.namedChildren(of: statement).first, string.nodeType == "string"
                else { break }
                if let spelling = syntax.spelling(string), spelling == "'use strict'" || spelling == "\"use strict\"" {
                    strict = true
                    break
                }
            }
            if !strict {
                var parent = body.parent?.parent
                while let current = parent {
                    if Self.isCallable(current), let outer = current.child(byFieldName: "body") {
                        strict = isStrict(outer)
                        break
                    }
                    if current.nodeType == "program" {
                        strict = isStrict(current)
                        break
                    }
                    parent = current.parent
                }
            }
            strictBodies[key] = strict
            return strict
        }

        private static func isCallable(_ node: Node) -> Bool {
            let kind = node.nodeType ?? ""
            return kind.contains("function") || kind == "method_definition"
        }

        func stableObject(for reference: Node) -> Node? {
            guard let name = syntax.name(reference) else { return nil }
            var parent = reference.parent
            while let scope = parent,
                  transparentNodes.contains(scope.nodeType ?? "") || scope.nodeType == "assignment_expression"
            {
                defer { parent = scope.parent }
                guard bindings(in: scope).contains(name) else { continue }
                let candidates = declarations(in: scope)[name] ?? []
                guard candidates.count == 1, let statement = candidates.first,
                      statement.nodeType == "lexical_declaration",
                      statement.child(byFieldName: "kind")?.nodeType == "const",
                      statement.range.location < reference.range.location,
                      !writes(in: scope).contains(name)
                else { return nil }
                for binding in syntax.namedChildren(of: statement) {
                    if let identifier = binding.child(byFieldName: "name"), syntax.name(identifier) == name,
                       let value = binding.child(byFieldName: "value"), value.nodeType == "object",
                       references[name]?.allSatisfy({ $0 == ScopeKey(reference) || $0 == ScopeKey(identifier) }) == true
                    {
                        return value
                    }
                }
                return nil
            }
            return nil
        }

        private func identifierReferences() -> [String: Set<ScopeKey>] {
            var references: [String: Set<ScopeKey>] = [:]
            var pending = [root]
            while let node = pending.popLast() {
                if ["identifier", "shorthand_property_identifier"].contains(node.nodeType ?? ""),
                   let name = syntax.name(node)
                {
                    references[name, default: []].insert(ScopeKey(node))
                }
                pending.append(contentsOf: syntax.namedChildren(of: node))
            }
            return references
        }
    }

    private static func blockBindings(in node: Node, using syntax: ScriptModuleSyntax) -> Set<String> {
        switch node.nodeType {
        case "program", "statement_block":
            return Set(syntax.namedChildren(of: node).flatMap { lexicalBindings(in: $0, using: syntax) })
        case "catch_clause":
            return Set(node.child(byFieldName: "parameter").map(syntax.bindingNames) ?? [])
        case "for_statement":
            return Set(node.child(byFieldName: "initializer").map { lexicalBindings(in: $0, using: syntax) } ?? [])
        case "for_in_statement":
            guard let kind = node.child(byFieldName: "kind")?.nodeType, kind == "let" || kind == "const",
                  let target = node.child(byFieldName: "left")
            else { return [] }
            return Set(syntax.bindingNames(target))
        case "switch_body":
            return Set(syntax.namedChildren(of: node).flatMap(syntax.namedChildren(of:))
                .flatMap { lexicalBindings(in: $0, using: syntax) })
        default:
            return []
        }
    }

    private static func lexicalBindings(in statement: Node, using syntax: ScriptModuleSyntax) -> [String] {
        switch statement.nodeType {
        case "lexical_declaration":
            declaratorNames(in: statement, using: syntax)
        case "function_declaration", "generator_function_declaration", "class_declaration":
            syntax.name(statement.child(byFieldName: "name")).map { [$0] } ?? []
        case "export_statement":
            statement.child(byFieldName: "declaration").map { lexicalBindings(in: $0, using: syntax) } ?? []
        case "import_statement":
            syntax.readImports(statement).flatMap { Array($0.0.names.keys) + Array($0.0.namespaces) }
        default:
            []
        }
    }

    private static func hoistedBindings(in body: Node, using syntax: ScriptModuleSyntax) -> Set<String> {
        var pending = [body]
        var names: Set<String> = []
        while let node = pending.popLast() {
            guard !opaqueNodes.contains(node.nodeType ?? "") else { continue }
            if node.nodeType == "variable_declaration" {
                names.formUnion(declaratorNames(in: node, using: syntax))
            } else if node.nodeType == "for_in_statement", node.child(byFieldName: "kind")?.nodeType == "var",
                      let target = node.child(byFieldName: "left")
            {
                names.formUnion(syntax.bindingNames(target))
            }
            pending.append(contentsOf: syntax.namedChildren(of: node))
        }
        return names
    }

    private static func declaratorNames(in statement: Node, using syntax: ScriptModuleSyntax) -> [String] {
        syntax.namedChildren(of: statement).compactMap { $0.child(byFieldName: "name") }.flatMap(syntax.bindingNames)
    }

    private static func writtenTarget(in node: Node) -> Node? {
        switch node.nodeType {
        case "assignment_expression", "augmented_assignment_expression", "for_in_statement":
            node.child(byFieldName: "left")
        case "update_expression":
            node.child(byFieldName: "argument")
        case "variable_declarator" where node.parent?.nodeType == "variable_declaration"
            && node.child(byFieldName: "value") != nil:
            node.child(byFieldName: "name")
        default:
            nil
        }
    }
}
