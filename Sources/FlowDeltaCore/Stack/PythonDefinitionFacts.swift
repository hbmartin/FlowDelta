import Foundation
import SwiftTreeSitter

enum PythonExecutionKind: Hashable, Sendable {
    case synchronous, coroutine, generator, asyncGenerator

    func exposesResult(awaited: Bool) -> Bool {
        switch self {
        case .synchronous: !awaited
        case .coroutine: awaited
        case .generator, .asyncGenerator: false
        }
    }
}

struct PythonParameter: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case positionalOnly, positionalOrKeyword, variadicPositional, keywordOnly, variadicKeyword
    }

    let name: String
    let kind: Kind
}

struct PythonCallableEffects: Hashable, Sendable {
    let kind: PythonExecutionKind
    var writes: Set<String>
    var annotatedResult: ReceiverTypeHint?
    var parameters: [PythonParameter] = []
    var usedParameters: Set<String> = []
    var iteratorParameters: Set<String> = []
    /// Parameters whose every read in this body iterates them at once, so the call consumes an argument
    /// iterator instead of keeping it.
    var directIteratorParameters: Set<String> = []
    /// The iterable builtins those iterations call by name, which a module binding could replace.
    var iterationBuiltins: Set<String> = []
}

struct PythonDeferredCall: Hashable, Sendable {
    let writes: [PythonExecutionKind: Set<String>]
    let result: ReceiverTypeHint?
    var annotation: ReceiverTypeHint?
    var comprehensions: Set<PythonReceiverFlow.DeferredComprehension> = []

    func exposesResult(awaited: Bool) -> Bool {
        writes.keys.allSatisfy { $0.exposesResult(awaited: awaited) }
    }
}

struct PythonDefinitionFacts: Sendable {
    struct Decorator: Equatable, Sendable {
        /// The dotted name it applies, such as `functools.lru_cache`, or nil for any other expression.
        let name: String?
        /// Whether it calls that name to make the decorator, as `@lru_cache(maxsize=None)` does.
        let called: Bool

        var path: [String] {
            name?.split(separator: ".").map(String.init) ?? []
        }
    }

    struct Callable: Sendable {
        let effects: PythonCallableEffects
        /// Outermost first, as written.
        let decorators: [Decorator]
    }

    enum Member: Equatable, Sendable {
        case method(Int)
        case other
        case ambiguous
    }

    struct Class: Sendable {
        let base: String?
        let members: [String: Member]

        var shadowingMembers: Set<String> {
            Set(members.keys.filter(shadows))
        }

        func shadows(_ name: String) -> Bool {
            switch members[name] {
            case .other, .ambiguous: true
            case .method, nil: false
            }
        }

        func admitsMethod(_ name: String, at offset: Int) -> Bool {
            switch members[name] {
            case let .method(declaration): declaration == offset
            case .other, .ambiguous: false
            case nil: true
            }
        }
    }

    var callables: [Int: Callable] = [:]
    var classes: [Int: Class] = [:]
}

extension PythonPackageBindings {
    mutating func readDefinitions(in root: Node, text: String) {
        var scopes: [Node] = []
        var parametersAt: [Int: [PythonParameter]] = [:]
        var watched: Set<String> = []
        var nodes = [root]
        while let node = nodes.popLast() {
            if Self.definitionScopes.contains(node.nodeType ?? ""), node.child(byFieldName: "body") != nil {
                scopes.append(node)
                let parameters = callableParameters(node.child(byFieldName: "parameters"), text: text)
                if !parameters.isEmpty {
                    parametersAt[node.range.location] = parameters
                    watched.formUnion(parameters.map(\.name))
                }
            }
            nodes.append(contentsOf: children(node))
        }

        var free: [Int: ParameterReads] = [:]
        // Each child's free reads are ready when its parent is summarized.
        for node in scopes.reversed() {
            guard let body = node.child(byFieldName: "body") else { continue }
            let parameters = parametersAt[node.range.location] ?? []
            let uses = callableBody(body, watching: watched, free: free, text: text)
            let local = uses.writes.union(uses.localDeclarations).union(parameters.map(\.name))
                .subtracting(uses.nonlocals)
            let isClass = node.nodeType == "class_definition"
            var outward = uses.direct.removing(local.union(uses.globals))
            // Methods skip their enclosing class namespace when resolving free variables.
            outward.include(isClass ? uses.nested : uses.nested.removing(local.union(uses.globals)))
            if !outward.reads.isEmpty {
                free[node.range.location] = outward
            }
            if isClass {
                let bases = node.child(byFieldName: "superclasses").map(children) ?? []
                let base = bases.count == 1 ? qualifiedBase(bases[0], text: text) : nil
                definitions.classes[node.range.location] = .init(
                    base: base, members: classBindings(in: body, text: text)
                )
            } else if node.nodeType == "function_definition" {
                recordCallable(node, uses: uses, parameters: parameters, text: text)
            }
        }
    }

    private static let definitionScopes: Set<String> = ["function_definition", "lambda", "class_definition"]

    private mutating func recordCallable(
        _ node: Node, uses: CallableBody, parameters: [PythonParameter], text: String
    ) {
        let isAsync = (0 ..< node.childCount).contains { node.child(at: $0)?.nodeType == "async" }
        let kind: PythonExecutionKind = if uses.yields {
            isAsync ? .asyncGenerator : .generator
        } else {
            isAsync ? .coroutine : .synchronous
        }
        let wrapped = node.parent?.nodeType == "decorated_definition" ? node.parent ?? node : node
        let decorators = children(wrapped).filter { $0.nodeType == "decorator" }.map { decorator in
            let expression = children(decorator).first
            let called = expression?.nodeType == "call"
            let applied = called ? expression?.child(byFieldName: "function") : expression
            return PythonDefinitionFacts.Decorator(
                name: applied.flatMap { qualifiedBase($0, text: text) }, called: called
            )
        }
        let names = Set(parameters.map(\.name))
        let local = uses.writes.union(uses.localDeclarations)
        let shadowed = uses.builtinIterations.filter { !$0.value.isDisjoint(with: local) }.keys
        let direct = uses.direct.iteratorReads.subtracting(uses.escapingReads).subtracting(uses.nested.reads)
            .subtracting(shadowed).intersection(names)
        var effects = PythonCallableEffects(
            kind: kind,
            writes: uses.globals.intersection(uses.writes),
            annotatedResult: node.child(byFieldName: "return_type").map {
                ReceiverTypeHint.read(typeTokens(in: $0, text: text), language: .python)
            },
            parameters: parameters,
            usedParameters: uses.direct.reads.union(uses.nested.reads).intersection(names),
            iteratorParameters: uses.direct.iteratorReads.union(uses.nested.iteratorReads).intersection(names),
            directIteratorParameters: direct,
            iterationBuiltins: direct.reduce(into: []) { $0.formUnion(uses.builtinIterations[$1] ?? []) }
        )
        if uses.yields, !decorators.allSatisfy(Self.keepsGenerator) {
            // A decorator such as `contextmanager` can run the body without iterating the call's result, so its
            // writes may happen at the call. Its parameters and result are the decorator's.
            effects = PythonCallableEffects(kind: .synchronous, writes: effects.writes)
        }
        definitions.callables[node.range.location] = .init(effects: effects, decorators: decorators)
    }

    /// Decorators that return the function they receive, or a descriptor that calls it unchanged.
    private static func keepsGenerator(_ decorator: PythonDefinitionFacts.Decorator) -> Bool {
        guard let leaf = decorator.path.last else { return false }
        return decorator.called ? leaf == "wraps"
            : ["staticmethod", "classmethod", "abstractmethod", "override", "final"].contains(leaf)
    }

    /// Whether a call through the class runs this method and returns its result: an outer `classmethod` or
    /// `staticmethod` that neither the class nor the module rebinds, with only result-preserving standard decorators
    /// inside it.
    func bindsToItsClass(_ callable: PythonDefinitionFacts.Callable, in owner: PythonDefinitionFacts.Class?) -> Bool {
        guard let outer = callable.decorators.first, !outer.called, let name = outer.name,
              ["classmethod", "staticmethod"].contains(name), owner?.members[name] == nil, explicitBinding(name) == nil
        else { return false }
        let inner = callable.decorators.dropFirst()
        guard !inner.isEmpty else { return true }
        let namespace = receiverNamespace
        return inner.allSatisfy { decorator in
            let path = decorator.path
            guard let root = path.first, owner?.members[root] == nil,
                  let origin = Self.standardOrigin(of: path, in: namespace)
            else { return false }
            return decorator.called ? origin == "functools.lru_cache" : Self.resultPreserving.contains(origin)
        }
    }

    private static let resultPreserving: Set<String> = [
        "functools.cache", "functools.lru_cache", "abc.abstractmethod", "typing.override", "typing_extensions.override"
    ]

    /// The `module.member` an imported decorator name refers to.
    private static func standardOrigin(of path: [String], in namespace: PythonReceiverNamespace) -> String? {
        guard let root = path.first else { return nil }
        switch namespace.binding(root, at: Int.max)?.pythonImport {
        case let .symbol(module, member)? where path.count == 1:
            return module + "." + member
        case let .namespace(module)? where path.count == 2:
            return module + "." + path[1]
        case let .package(modules)? where path.count == 2 && modules.contains(root):
            return root + "." + path[1]
        default:
            return nil
        }
    }

    private func callableParameters(_ list: Node?, text: String) -> [PythonParameter] {
        guard let list else { return [] }
        let nodes = children(list)
        let positionalOnly = nodes.firstIndex { $0.nodeType == "positional_separator" } ?? 0
        var keywordOnly = false
        return nodes.enumerated().compactMap { index, parameter in
            if parameter.nodeType == "keyword_separator" {
                keywordOnly = true
                return nil
            }
            let named = parameter.child(byFieldName: "name")
                ?? (parameter.nodeType == "typed_parameter" ? children(parameter).first : parameter)
            guard let named else { return nil }
            let kind: PythonParameter.Kind
            switch named.nodeType {
            case "list_splat_pattern":
                kind = .variadicPositional
                keywordOnly = true
            case "dictionary_splat_pattern":
                kind = .variadicKeyword
            default:
                kind = keywordOnly ? .keywordOnly : index < positionalOnly ? .positionalOnly : .positionalOrKeyword
            }
            let target = kind == .variadicPositional || kind == .variadicKeyword ? children(named).first : named
            guard let name = spelling(target, in: text), MemberReferences.isIdentifier(name) else { return nil }
            return PythonParameter(name: name, kind: kind)
        }
    }

    private struct ParameterReads {
        var reads: Set<String> = []
        var iteratorReads: Set<String> = []

        func removing(_ names: Set<String>) -> Self {
            Self(reads: reads.subtracting(names), iteratorReads: iteratorReads.subtracting(names))
        }

        mutating func include(_ other: Self) {
            reads.formUnion(other.reads)
            iteratorReads.formUnion(other.iteratorReads)
        }
    }

    private struct CallableBody {
        var globals: Set<String> = []
        var nonlocals: Set<String> = []
        var writes: Set<String> = []
        var localDeclarations: Set<String> = []
        var direct = ParameterReads()
        var nested = ParameterReads()
        /// Watched names this body reads other than in an identity test or an immediate iteration.
        var escapingReads: Set<String> = []
        /// The iterable builtins each watched name is passed to for an immediate iteration.
        var builtinIterations: [String: Set<String>] = [:]
        var yields = false
    }

    private enum Iteration {
        case syntax
        case builtin(String)
    }

    private func callableBody(
        _ body: Node, watching names: Set<String>, free: [Int: ParameterReads], text: String
    ) -> CallableBody {
        var summary = CallableBody()
        // A generator expression's body and later clauses run only when something advances it.
        var pending: [(Node, Set<String>, lazy: Bool)] = [(body, [], false)]
        while let (node, masked, lazy) = pending.popLast() {
            if PythonReceiverFlow.comprehensions.contains(node.nodeType ?? "") {
                let deferred = lazy || node.nodeType == "generator_expression"
                pending += comprehensionReads(in: node, masked: masked, text: text).map { part, mask, first in
                    (part, mask, first ? lazy : deferred)
                }
                continue
            }
            let declaration = node.child(byFieldName: "definition") ?? node
            if Self.definitionScopes.contains(declaration.nodeType ?? "") {
                if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                    summary.writes.insert(name)
                }
                if let captured = free[declaration.range.location] {
                    summary.nested.include(captured.removing(masked))
                }
                pending += children(node).filter { $0.nodeType == "decorator" }.map { ($0, masked, lazy) }
                if let parameters = declaration.child(byFieldName: "parameters") {
                    pending += children(parameters).compactMap { $0.child(byFieldName: "value") }
                        .map { ($0, masked, lazy) }
                }
                if let bases = declaration.child(byFieldName: "superclasses") {
                    pending.append((bases, masked, lazy))
                }
                continue
            }
            if node.nodeType == "global_statement" {
                summary.globals.formUnion(children(node).compactMap { spelling($0, in: text) })
                continue
            }
            if node.nodeType == "nonlocal_statement" {
                summary.nonlocals.formUnion(children(node).compactMap { spelling($0, in: text) })
                continue
            }
            if node.nodeType == "yield" {
                summary.yields = true
            }
            if !names.isEmpty, node.nodeType == "identifier", let name = spelling(node, in: text),
               names.contains(name), !masked.contains(name), isLexicalReference(node)
            {
                recordRead(of: name, at: node, lazy: lazy, text: text, into: &summary)
            }
            summary.writes.formUnion(targets(in: node).flatMap { self.names(in: $0, text: text) })
            summary.writes.formUnion(importedNames(of: node, text: text))
            recordLocalDeclarations(in: node, text: text, into: &summary)
            pending += children(node).map { ($0, masked, lazy) }
        }
        return summary
    }

    private func recordRead(
        of name: String, at node: Node, lazy: Bool, text: String, into summary: inout CallableBody
    ) {
        summary.direct.reads.insert(name)
        guard !isIdentityRead(node) else { return }
        summary.direct.iteratorReads.insert(name)
        switch lazy ? nil : iteration(of: node, text: text) {
        case .syntax?:
            break
        case let .builtin(function)?:
            summary.builtinIterations[name, default: []].insert(function)
        case nil:
            summary.escapingReads.insert(name)
        }
    }

    /// The comprehension's parts with the names each sees bound, marking its first iterable.
    private func comprehensionReads(
        in node: Node, masked: Set<String>, text: String
    ) -> [(Node, Set<String>, first: Bool)] {
        let parts = children(node)
        let clauses = parts.filter { $0.nodeType == "for_in_clause" }
        let targets = clauses.compactMap { $0.child(byFieldName: "left") }.flatMap { names(in: $0, text: text) }
        let local = masked.union(targets)
        return parts.flatMap { part -> [(Node, Set<String>, first: Bool)] in
            if part.nodeType == "for_in_clause" {
                let first = part == clauses.first
                let source = part.child(byFieldName: "right").map { [($0, first ? masked : local, first)] } ?? []
                let target = part.child(byFieldName: "left").map { [($0, local, false)] } ?? []
                return source + target
            }
            return [(part, local, false)]
        }
    }

    /// How a read iterates its value before the statement holding it completes, if it does.
    private func iteration(of node: Node, text: String) -> Iteration? {
        var operand = node
        while let parent = operand.parent, parent.nodeType == "parenthesized_expression" {
            operand = parent
        }
        guard let parent = operand.parent else { return nil }
        switch parent.nodeType {
        case "list_splat":
            return .syntax
        case "for_statement":
            return parent.child(byFieldName: "right") == operand ? .syntax : nil
        case "for_in_clause":
            let eager = ["list_comprehension", "set_comprehension", "dictionary_comprehension"]
                .contains(parent.parent?.nodeType ?? "")
            return eager && parent.child(byFieldName: "right") == operand ? .syntax : nil
        case "assignment":
            let unpacking = ["pattern_list", "tuple_pattern", "list_pattern"]
                .contains(parent.child(byFieldName: "left")?.nodeType ?? "")
            return unpacking && parent.child(byFieldName: "right") == operand ? .syntax : nil
        case "argument_list":
            guard children(parent).first == operand, let call = parent.parent, call.nodeType == "call",
                  let function = call.child(byFieldName: "function"), function.nodeType == "identifier",
                  let name = spelling(function, in: text),
                  PythonReceiverFlow.synchronousIterableBuiltins.contains(name)
            else { return nil }
            return .builtin(name)
        default:
            return nil
        }
    }

    private func isLexicalReference(_ node: Node) -> Bool {
        guard let parent = node.parent else { return true }
        if parent.nodeType == "attribute", node == parent.child(byFieldName: "attribute") {
            return false
        }
        if parent.nodeType == "keyword_argument", node == parent.child(byFieldName: "name") {
            return false
        }
        return true
    }

    private func isIdentityRead(_ node: Node) -> Bool {
        var operand = node
        while let parent = operand.parent, parent.nodeType == "parenthesized_expression" {
            operand = parent
        }
        guard let parent = operand.parent, parent.nodeType == "comparison_operator" else { return false }
        return (0 ..< parent.childCount).allSatisfy { index in
            guard let child = parent.child(at: index) else { return true }
            return child.isNamed || child.nodeType == "is" || child.nodeType == "is not"
        }
    }

    private func recordLocalDeclarations(in node: Node, text: String, into summary: inout CallableBody) {
        switch node.nodeType {
        case "assignment" where node.child(byFieldName: "right") == nil:
            if let target = node.child(byFieldName: "left") {
                summary.localDeclarations.formUnion(names(in: target, text: text))
            }
        case "case_clause":
            for pattern in children(node) where pattern.nodeType == "case_pattern" {
                summary.localDeclarations.formUnion(matchCaptures(in: pattern, text: text))
            }
        default:
            break
        }
    }

    private func isPropertyAccessor(_ node: Node, text: String) -> Bool {
        children(node).contains { decorator in
            guard decorator.nodeType == "decorator", let expression = children(decorator).first,
                  let path = qualifiedBase(expression, text: text)?.split(separator: "."), let leaf = path.last
            else { return false }
            return ["property", "cached_property", "abstractproperty"].contains(leaf)
                || path.count > 1 && ["getter", "setter", "deleter"].contains(leaf)
        }
    }

    private func classBindings(in body: Node, text: String) -> [String: PythonDefinitionFacts.Member] {
        typealias Member = PythonDefinitionFacts.Member
        var events: [(offset: Int, name: String, member: Member, conditional: Bool)] = []
        var pending = [(body, false)]
        while let (node, conditional) = pending.popLast() {
            let declaration = node.child(byFieldName: "definition") ?? node
            let end = NSMaxRange(node.range)
            switch declaration.nodeType {
            case "function_definition", "class_definition":
                if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                    let member: Member = declaration.nodeType == "function_definition"
                        && !isPropertyAccessor(node, text: text) ? .method(declaration.range.location) : .other
                    events.append((end, name, member, conditional))
                }
            case "lambda":
                continue
            default:
                let branching = conditional || Self.conditional.contains(node.nodeType ?? "")
                let writes = targets(in: node).flatMap { names(in: $0, text: text) }
                    + importedNames(of: node, text: text)
                events += writes.map { (end, $0, .other, branching) }
                let children = children(node)
                if node.nodeType == "case_clause" {
                    for pattern in children where pattern.nodeType == "case_pattern" {
                        events += matchCaptures(in: pattern, text: text).map {
                            (NSMaxRange(pattern.range), $0, .other, true)
                        }
                    }
                }
                pending += children.map {
                    ($0, $0.nodeType == "finally_clause" ? conditional : branching)
                }
            }
        }
        var bindings: [String: Member] = [:]
        for event in events.sorted(by: { $0.offset < $1.offset }) {
            if !event.conditional || bindings[event.name] == event.member {
                bindings[event.name] = event.member
            } else {
                bindings[event.name] = .ambiguous
            }
        }
        return bindings
    }

    private func importedNames(of node: Node, text: String) -> Set<String> {
        guard ["import_statement", "import_from_statement"].contains(node.nodeType ?? ""),
              let statement = spelling(node, in: text)
        else { return [] }
        return Set(MemberImports.moduleImports(in: statement, language: .python).flatMap {
            Array($0.names.keys) + Array($0.namespaces)
        })
    }

    private func typeTokens(in node: Node, text: String) -> [String] {
        if node.childCount == 0 {
            return spelling(node, in: text).map { [$0] } ?? []
        }
        return (0 ..< node.childCount).compactMap { node.child(at: $0) }.flatMap { typeTokens(in: $0, text: text) }
    }

    private func qualifiedBase(_ node: Node, text: String) -> String? {
        if node.nodeType == "identifier" {
            return spelling(node, in: text)
        }
        guard node.nodeType == "attribute", let receiver = node.child(byFieldName: "object"),
              let prefix = qualifiedBase(receiver, text: text),
              let name = spelling(node.child(byFieldName: "attribute"), in: text)
        else { return nil }
        return prefix + "." + name
    }
}
