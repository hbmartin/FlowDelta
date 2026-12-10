import FlowDeltaCore

enum PythonNamespaceBinding: Hashable, Sendable {
    case imported(origin: CallImports.Origin?, alias: String?)
    case function(at: Int)
    case opaque

    func imports(for name: String) -> CallImports? {
        guard case let .imported(origin, alias) = self else { return nil }
        var imports = CallImports()
        imports.setPythonBinding(name, origin: origin, alias: alias)
        return imports
    }
}

/// A module namespace after its declarations have executed. A conditional declaration adds an alternative, and an
/// unconditional declaration replaces the previous binding.
struct PythonModuleImports: Sendable {
    private let bindings: [String: PythonNamespaceBinding]
    private let localBindings: [String: PythonNamespaceBinding]
    let isAvailable: Bool
    private(set) var imports = CallImports()

    init(root: SyntaxNode) {
        isAvailable = true
        let suite = PythonNamespaceEvent.inSuite(root, collectComprehensionBindings: true)
        // A builtin is the binding that a conditional module definition of its name may leave in place.
        localBindings = suite.reduce(into: [:]) { result, entry in
            result[entry.key] = PythonNamespaceEvent.binding(
                in: entry.value,
                hasOuterBinding: Self.builtinCallables.contains(entry.key)
            ) ?? .opaque
        }
        bindings = suite.mapValues { events in
            let binding = PythonNamespaceEvent.binding(in: events)
            if case .function = binding {
                return PythonNamespaceEvent.binding(in: events, hasOuterBinding: true) ?? .opaque
            }
            return binding ?? .opaque
        }
        for (name, binding) in bindings {
            if case let .imported(origin, alias) = binding {
                imports.setPythonBinding(name, origin: origin, alias: alias)
            }
        }
    }

    private init() {
        bindings = [:]
        localBindings = [:]
        isAvailable = false
    }

    static let unavailable = Self()

    /// The functions and classes that Python's `builtins` module provides to every module.
    static let builtinCallables: Set<String> = [
        "__import__", "abs", "aiter", "all", "anext", "any", "ascii", "bin", "bool", "breakpoint", "bytearray",
        "bytes", "callable", "chr", "classmethod", "compile", "complex", "copyright", "credits", "delattr", "dict",
        "dir", "divmod", "enumerate", "eval", "exec", "exit", "filter", "float", "format", "frozenset", "getattr",
        "globals", "hasattr", "hash", "help", "hex", "id", "input", "int", "isinstance", "issubclass", "iter", "len",
        "license", "list", "locals", "map", "max", "memoryview", "min", "next", "object", "oct", "open", "ord",
        "pow", "print", "property", "quit", "range", "repr", "reversed", "round", "set", "setattr", "slice",
        "sorted", "staticmethod", "str", "sum", "super", "tuple", "type", "vars", "zip"
    ]

    func binding(named name: String, local: Bool = false) -> PythonNamespaceBinding? {
        isAvailable ? (local ? localBindings[name] : bindings[name]) : .opaque
    }
}

enum PythonComprehension {
    static let kinds: Set<String> = [
        "list_comprehension", "dictionary_comprehension", "set_comprehension", "generator_expression"
    ]

    /// Lambda defaults execute where the lambda is created. The lambda's body has its own scope.
    static func escapingAssignmentTargets(in node: SyntaxNode) -> Set<String> {
        var names: Set<String> = []
        var pending = [node]
        while let current = pending.popLast() {
            if current.kind == "lambda" {
                pending.append(contentsOf: PythonEvaluatedExpressions.beforeBody(of: current))
                continue
            }
            if current.kind == "named_expression" {
                CallResolver.collectBindingTargets(of: current, family: .python, into: &names)
            }
            pending.append(contentsOf: current.children)
        }
        return names
    }
}

/// A class suite inside a callable executes in its own namespace. Class-local bindings are visible only after
/// their declaration; an inner class suite starts a fresh namespace.
struct PythonClassScope {
    let range: Range<Int>
    private let bindings: [String: [PythonNamespaceEvent]]

    private init(body: SyntaxNode) {
        range = body.range.start.utf16Offset ..< body.range.end.utf16Offset
        bindings = PythonNamespaceEvent.inSuite(body)
    }

    func binding(named name: String, at offset: Int) -> PythonNamespaceBinding? {
        guard let events = bindings[name] else { return nil }
        return PythonNamespaceEvent.binding(in: events.prefix { $0.offset <= offset }, hasOuterBinding: true)
    }

    static func inBody(_ body: SyntaxNode) -> [Self] {
        var scopes: [Self] = []
        var pending = [body]
        while let node = pending.popLast() {
            switch node.kind {
            case "function_definition", "lambda":
                continue
            case "class_definition":
                if let body = node.firstChild(fieldName: "body") {
                    scopes.append(Self(body: body))
                }
            default:
                break
            }
            pending.append(contentsOf: node.children.reversed())
        }
        return scopes
    }
}

private struct PythonNamespaceEvent {
    let offset: Int
    let value: PythonNamespaceBinding
    let conditional: Bool

    static func inSuite(_ root: SyntaxNode, collectComprehensionBindings: Bool = false) -> [String: [Self]] {
        var events: [String: [Self]] = [:]
        var pending = root.children.reversed().map { ($0, false) }
        while let (node, conditional) = pending.popLast() {
            let statement = PythonEvaluatedExpressions.declaration(in: node)
            let offset = node.range.end.utf16Offset
            switch statement.kind {
            case "class_definition", "function_definition":
                guard let name = statement.firstChild(fieldName: "name") else { continue }
                let value: PythonNamespaceBinding = statement.kind == "function_definition"
                    ? .function(at: statement.range.start.utf16Offset) : .opaque
                events[name.text, default: []].append(Self(offset: offset, value: value, conditional: conditional))
                pending.append(contentsOf: PythonEvaluatedExpressions.beforeBody(of: node).reversed().map {
                    ($0, conditional)
                })
            case "lambda":
                pending.append(contentsOf: PythonEvaluatedExpressions.beforeBody(of: node).reversed().map {
                    ($0, conditional)
                })
            case let kind where PythonComprehension.kinds.contains(kind):
                guard collectComprehensionBindings else { continue }
                // A comprehension may not iterate. A generator may not be consumed at all.
                for name in PythonComprehension.escapingAssignmentTargets(in: node) {
                    events[name, default: []].append(Self(offset: offset, value: .opaque, conditional: true))
                }
            case "import_statement", "import_from_statement":
                let imported = CallImports(text: statement.text, language: .python)
                for name in Set(imported.aliases.keys).union(imported.origins.keys) {
                    let value = PythonNamespaceBinding.imported(
                        origin: imported.origins[name],
                        alias: imported.aliases[name]
                    )
                    events[name, default: []].append(Self(offset: offset, value: value, conditional: conditional))
                }
            default:
                let nested = conditional || conditionalKinds.contains(node.kind)
                var names: Set<String> = []
                if node.kind != "assignment" || node.firstChild(fieldName: "right") != nil {
                    CallResolver.collectBindingTargets(of: node, family: .python, into: &names)
                }
                let boundAt = node.kind == "for_statement"
                    ? node.firstChild(fieldName: "right")?.range.end.utf16Offset ?? offset : offset
                for name in names {
                    events[name, default: []].append(Self(offset: boundAt, value: .opaque, conditional: nested))
                }
                pending.append(contentsOf: node.children.reversed().map {
                    ($0, $0.kind == "finally_clause" ? conditional : nested)
                })
            }
        }
        return events.mapValues { $0.sorted { $0.offset < $1.offset } }
    }

    static func binding(in events: some BidirectionalCollection<Self>, hasOuterBinding: Bool = false)
        -> PythonNamespaceBinding?
    {
        guard let last = events.last else { return nil }
        for event in events.reversed() {
            guard event.value == last.value else { return .opaque }
            if !event.conditional {
                return last.value
            }
        }
        return hasOuterBinding ? .opaque : last.value
    }

    private static let conditionalKinds: Set<String> = [
        "for_statement", "if_statement", "match_statement", "try_statement", "while_statement", "with_statement"
    ]
}
