extension PythonReceiverFlow {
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

    /// Whether a name written at these sites holds one value from `offset` on: it is written once, before `offset`.
    /// A name the body never writes belongs to an enclosing scope, which decided this already.
    static func isStable(_ sites: [Int]?, before offset: Int) -> Bool {
        guard let sites else { return true }
        return sites.count == 1 && sites[0] < offset
    }

    /// Where a function body writes each name it binds: its parameters at the body's start, an assignment, import,
    /// loop or definition where the statement ends, a match capture where its pattern ends, and `Int.max` for a name
    /// another scope can rebind at any time (one declared `global` or `nonlocal` here or `nonlocal` in a nested body).
    /// A loop's target is written where the loop ends, so a closure in the loop never sees it as stable.
    static func writeSites(in body: SyntaxNode, parameters: Set<String>) -> [String: [Int]] {
        var sites: [String: [Int]] = [:]
        for name in parameters {
            sites[name, default: []].append(body.range.start.utf16Offset)
        }
        var pending = [body]
        while let node = pending.popLast() {
            let found = writes(at: node)
            for (name, offset) in found.writes {
                sites[name, default: []].append(offset)
            }
            pending.append(contentsOf: found.children)
        }
        return sites
    }

    /// The names a node writes in its own scope, each with where, and its children that can write more.
    private static func writes(at node: SyntaxNode) -> (writes: [(String, Int)], children: [SyntaxNode]) {
        let definition = PythonEvaluatedExpressions.declaration(in: node)
        let end = node.range.end.utf16Offset
        switch definition.kind {
        case "function_definition", "lambda", "class_definition":
            let name = definition.firstChild(fieldName: "name").map { [($0.text, end)] } ?? []
            let rebound = definition.firstChild(fieldName: "body").map(nonlocals(within:)) ?? []
            let base = definition.firstChild(fieldName: "superclasses").map { [$0] } ?? []
            return (name + rebound.map { ($0, Int.max) }, PythonEvaluatedExpressions.beforeBody(of: node) + base)
        case "global_statement", "nonlocal_statement":
            return (node.children.filter { $0.kind == "identifier" }.map { ($0.text, Int.max) }, [])
        case "import_statement", "import_from_statement":
            return (imports(in: definition).keys.map { ($0, end) }, [])
        case "case_clause":
            let patterns = node.children.filter { $0.kind == "case_pattern" }
            let captures = patterns.flatMap { pattern in
                matchCaptures(pattern).map { ($0, pattern.range.end.utf16Offset) }
            }
            return (captures, definition.children.filter { $0.isNamed && $0.kind != "case_pattern" })
        default:
            return (targets(of: definition).map { ($0, end) }, definition.children.filter(\.isNamed))
        }
    }

    /// Every name a `nonlocal` statement anywhere in the body declares, nested bodies included.
    private static func nonlocals(within body: SyntaxNode) -> [String] {
        guard body.text.contains("nonlocal") else { return [] }
        var names: [String] = []
        var pending = [body]
        while let node = pending.popLast() {
            if node.kind == "nonlocal_statement" {
                names += node.children.filter { $0.kind == "identifier" }.map(\.text)
            } else {
                pending.append(contentsOf: node.children.filter(\.isNamed))
            }
        }
        return names
    }

    /// Every identifier in the subtree.
    static func identifiers(in node: SyntaxNode) -> Set<String> {
        var names: Set<String> = []
        var pending = [node]
        while let next = pending.popLast() {
            if next.kind == "identifier" {
                names.insert(next.text)
            } else {
                pending.append(contentsOf: next.children.filter(\.isNamed))
            }
        }
        return names
    }
}

extension PythonReceiverFlow.State {
    /// The state `record` stored as this binding.
    init(_ binding: MemberReceiverBindings.Binding) {
        if let imported = binding.pythonImport {
            self = .imported(imported)
        } else if let declaration = binding.pythonModuleClass {
            self = .localClass(declaration)
        } else if let callable = binding.pythonCallableEffects {
            self = .callable(callable, result: binding.pythonCallResult)
        } else if let deferred = binding.pythonDeferredCall {
            self = .deferred(deferred)
        } else if let classObject = binding.pythonClassObject {
            self = .classObject(classObject)
        } else if binding.hint != ReceiverTypeHint() {
            self = .type(binding.hint)
        } else {
            self = binding.evidence == .variable ? .variable : .unknown
        }
    }
}
