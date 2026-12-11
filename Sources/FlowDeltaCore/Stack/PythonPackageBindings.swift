import Foundation
import SwiftTreeSitter
import TreeSitterPython

/// Module bindings, including the package attributes installed by its initializer.
/// Only the first load of a package child implicitly writes the package attribute.
struct PythonPackageBindings: Sendable {
    enum Binding: Equatable, Sendable {
        case nestedClass(offset: Int)
        case callable(offset: Int)
        case submodule
        case unknown
    }

    private enum Step {
        case visit(Node, conditional: Bool, publishesNames: Bool, executes: Bool)
        case publish(String, Binding, conditional: Bool, offset: Int)
        case invalidate(Set<String>, conditional: Bool, offset: Int)
        case enterManager(Node, scope: Int, conditional: Bool, isAsync: Bool)
        case leaveManagers(scope: Int, conditional: Bool, offset: Int)
    }

    private var bindings: [String: Binding] = [:]
    private var firstBindings: [String: Int] = [:]
    private var firstWildcard: Int?
    private var wildcardOffsets: [Int] = []
    private var possibleCallables: [String: Set<Int>] = [:]
    private var callableEvents: [String: [(offset: Int, declarations: Set<Int>)]] = [:]
    private var receiverValues: [String: PythonReceiverNamespace.Value] = [:]
    private var receiverEvents: [String: [PythonReceiverNamespace.Event]] = [:]
    private var loaded: Set<String> = []
    private var maybeLoaded: Set<String> = []
    private var hasWildcardImport = false
    var definitions = PythonDefinitionFacts()
    /// The module's bindings as receivers read them, built once its facts are read.
    private(set) var receiverNamespace = PythonReceiverNamespace()
    private let path: String
    private let isPackage: Bool
    private var appliesModuleEffects = false
    private var managerExits: [Int: [Set<String>]] = [:]

    private init(path: String, isPackage: Bool, definitions: PythonDefinitionFacts, appliesModuleEffects: Bool) {
        self.path = path
        self.isPackage = isPackage
        self.definitions = definitions
        self.appliesModuleEffects = appliesModuleEffects
    }

    static func byRevision(
        _ snapshots: [MemberIndex.Side: [String: SourceSnapshot]]
    ) -> [MemberIndex.Side: [String: Self]] {
        let baseSnapshots = snapshots[.base] ?? [:]
        let base = baseSnapshots.compactMapValues(\.pythonFacts)
        let target = (snapshots[.target] ?? [:]).reduce(into: [String: Self]()) { facts, entry in
            let old = baseSnapshots[entry.key]
            facts[entry.key] = if entry.value.language == old?.language, entry.value.text == old?.text {
                base[entry.key]
            } else {
                entry.value.pythonFacts
            }
        }
        return [.base: base, .target: target]
    }

    init?(snapshot: SourceSnapshot, parsedRoot: Node? = nil) {
        let isInitializer = snapshot.path.split(separator: "/").last == "__init__.py"
        guard snapshot.language == .python,
              isInitializer || snapshot.text.contains("class") || snapshot.text.contains("import")
              || snapshot.text.contains("def")
        else { return nil }
        guard let root = parsedRoot ?? Self.parse(snapshot.text) else { return nil }
        self.init(path: snapshot.path, isPackage: isInitializer, definitions: .init(), appliesModuleEffects: false)
        let hasError = root.hasError
        if hasError {
            // Keep definition facts outside the broken syntax, including intact nested definitions.
            var pending = [root]
            while let node = pending.popLast() {
                if node.hasError {
                    pending += children(node)
                } else {
                    readDefinitions(in: node, text: snapshot.text)
                }
            }
        } else {
            readDefinitions(in: root, text: snapshot.text)
        }
        // Only intact module statements have a known binding scope in a partially parsed file.
        let statements = children(root)
        let bindingStatements = hasError ? statements.filter { !$0.hasError && !$0.isMissing } : statements
        read(bindingStatements, text: snapshot.text)
        receiverNamespace = PythonReceiverNamespace(
            events: receiverEvents,
            callables: [:],
            classes: [:],
            firstBindings: firstBindings,
            firstWildcard: firstWildcard,
            writeEvents: [:]
        )
        classifyDecorators()
        if definitions.callables.values.contains(where: { callable in
            let writes = callable.effects.writesByExecutionKind
            return [.synchronous, .managerEnter, .managerExit].contains { writes[$0]?.isEmpty == false }
        }) {
            self = Self(path: path, isPackage: isPackage, definitions: definitions, appliesModuleEffects: true)
            read(bindingStatements, text: snapshot.text)
        }
        receiverNamespace = makeReceiverNamespace()
        callableEvents.removeAll()
    }

    private func makeReceiverNamespace() -> PythonReceiverNamespace {
        PythonReceiverNamespace(
            events: receiverEvents,
            callables: definitions.callables.mapValues(\.effects),
            classes: definitions.classes,
            firstBindings: firstBindings,
            firstWildcard: firstWildcard,
            writeEvents: callableEvents.mapValues { events in
                events.map { event in
                    var writes: [PythonExecutionKind: Set<String>] = [:]
                    for declaration in event.declarations {
                        for (kind, possible) in definitions.callables[declaration]?.effects
                            .writesByExecutionKind ?? [:]
                        {
                            writes[kind, default: []].formUnion(possible)
                        }
                    }
                    return PythonReceiverNamespace.WriteEvent(offset: event.offset, writes: writes)
                }
            }
        )
    }

    private static func parse(_ text: String) -> Node? {
        let parser = Parser()
        guard (try? parser.setLanguage(Language(language: tree_sitter_python()))) != nil else { return nil }
        return parser.parse(text)?.rootNode
    }

    func binding(_ name: String) -> Binding? {
        bindings[name] ?? (hasWildcardImport ? .unknown : nil)
    }

    private mutating func read(_ statements: [Node], text: String) {
        var pending = statements.reversed().map {
            Step.visit($0, conditional: false, publishesNames: true, executes: appliesModuleEffects)
        }
        while let step = pending.popLast() {
            switch step {
            case let .publish(name, value, conditional, offset):
                set(name, to: value, conditional: conditional, at: offset)
            case let .visit(node, conditional, publishesNames, executes):
                read(
                    node,
                    text: text,
                    conditional: conditional,
                    publishesNames: publishesNames,
                    executes: executes,
                    pending: &pending
                )
            case let .invalidate(names, conditional, offset):
                for name in names.sorted() {
                    set(name, to: .unknown, conditional: conditional, at: offset)
                }
            case let .enterManager(item, scope, conditional, isAsync):
                enterManager(
                    item,
                    scope: scope,
                    conditional: conditional,
                    isAsync: isAsync,
                    text: text,
                    pending: &pending
                )
            case let .leaveManagers(scope, conditional, offset):
                for names in (managerExits.removeValue(forKey: scope) ?? []).reversed() {
                    for name in names.sorted() {
                        set(name, to: .unknown, conditional: conditional, at: offset)
                    }
                }
            }
        }
    }

    private mutating func read(
        _ node: Node, text: String, conditional: Bool, publishesNames: Bool, executes: Bool, pending: inout [Step]
    ) {
        let declaration = node.child(byFieldName: "definition") ?? node
        switch declaration.nodeType {
        case "class_definition", "function_definition", "lambda":
            readDefinition(
                node,
                declaration: declaration,
                text: text,
                conditional: conditional,
                publishesNames: publishesNames,
                pending: &pending
            )
        case "import_statement", "import_from_statement":
            readImport(node, text: text, conditional: conditional, publishesNames: publishesNames)
        case "with_statement" where executes && publishesNames:
            readManagers(node, conditional: conditional, pending: &pending)
        default:
            if executes, publishesNames, node.nodeType == "call" {
                let writes = moduleCallees(of: node, text: text).reduce(into: Set<String>()) { writes, callee in
                    writes.formUnion(callee.writesByExecutionKind[.synchronous] ?? [])
                }
                if !writes.isEmpty {
                    pending.append(.invalidate(writes, conditional: conditional, offset: NSMaxRange(node.range)))
                }
            }
            let nested = conditional || Self.conditional.contains(node.nodeType ?? "")
            let children = children(node)
            if publishesNames {
                let writes = targets(in: node).flatMap { names(in: $0, text: text) }
                if node.nodeType == "for_statement" {
                    let offset = node.child(byFieldName: "body").map(\.range.location) ?? NSMaxRange(node.range)
                    for name in writes {
                        set(name, to: .unknown, conditional: nested, at: offset)
                    }
                } else {
                    pending.append(contentsOf: writes.map {
                        .publish($0, .unknown, conditional: nested, offset: NSMaxRange(node.range))
                    })
                }
                if node.nodeType == "case_clause" {
                    for pattern in children where pattern.nodeType == "case_pattern" {
                        for name in matchCaptures(in: pattern, text: text) {
                            set(name, to: .unknown, conditional: nested, at: NSMaxRange(pattern.range))
                        }
                    }
                }
            }
            pending.append(contentsOf: children.reversed().map {
                .visit(
                    $0,
                    conditional: $0.nodeType == "finally_clause" ? conditional : nested,
                    publishesNames: publishesNames,
                    executes: executes && node.nodeType != "generator_expression"
                )
            })
        }
    }

    private mutating func readDefinition(
        _ node: Node,
        declaration: Node,
        text: String,
        conditional: Bool,
        publishesNames: Bool,
        pending: inout [Step]
    ) {
        if publishesNames {
            let evaluated = children(node).filter { $0.nodeType == "decorator" }
                + children(declaration).filter {
                    ["parameters", "lambda_parameters", "argument_list"].contains($0.nodeType ?? "")
                }
            readEvaluatedBindings(evaluated, text: text, conditional: conditional)
            if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                let value: Binding = if declaration.nodeType == "class_definition" {
                    .nestedClass(offset: declaration.range.location)
                } else if declaration.nodeType == "function_definition" {
                    .callable(offset: declaration.range.location)
                } else {
                    .unknown
                }
                pending.append(.publish(name, value, conditional: conditional, offset: NSMaxRange(node.range)))
            }
        }
        if isPackage, declaration.nodeType == "class_definition",
           let body = declaration.child(byFieldName: "body")
        {
            pending.append(.visit(body, conditional: conditional, publishesNames: false, executes: false))
        }
    }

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

    private mutating func readImport(
        _ node: Node, text: String, conditional: Bool, publishesNames: Bool
    ) {
        let offset = NSMaxRange(node.range)
        let source = spelling(node.child(byFieldName: "module_name"), in: text)
        let fromSelf = isPackage
            && source.map { MemberImports.module($0, importedBy: path, is: path, family: .python) } == true
        if let source, let child = directChild(of: source) {
            load(child.name, conditional: conditional, at: offset)
        }
        if publishesNames, children(node).contains(where: { $0.nodeType == "wildcard_import" }) {
            hasWildcardImport = true
            firstWildcard = firstWildcard ?? offset
            wildcardOffsets.append(offset)
            bindings = bindings.mapValues { _ in .unknown }
            for name in Array(receiverValues.keys) {
                updateReceiver(name, to: .unknown, at: offset)
            }
        }
        for index in 0 ..< node.childCount where node.fieldNameForChild(at: index) == "name" {
            guard let item = node.child(at: index),
                  let imported = spelling(item.child(byFieldName: "name") ?? item, in: text)
            else { continue }
            let alias = spelling(item.child(byFieldName: "alias"), in: text)
            if source == nil {
                readModule(imported, alias: alias, conditional: conditional, publishesNames: publishesNames, at: offset)
            } else if fromSelf {
                // 'from . import child' can read an attribute already installed by the initializer.
                if binding(imported) == nil {
                    load(imported, conditional: conditional, at: offset)
                }
                if publishesNames, let alias, alias != imported {
                    set(alias, to: .unknown, conditional: conditional, at: offset)
                }
            } else if publishesNames, let source {
                let local = alias ?? imported
                let previous = receiverValues[local] ?? (binding(local) == nil ? nil : .unknown)
                set(local, to: .unknown, conditional: conditional, at: offset)
                let origin = MemberReceiverBindings.PythonImportBinding.symbol(module: source, member: imported)
                updateReceiver(local, to: importedValue(origin, conditional: conditional, after: previous), at: offset)
            }
        }
    }

    private mutating func readModule(
        _ module: String, alias: String?, conditional: Bool, publishesNames: Bool, at offset: Int
    ) {
        let child = directChild(of: module)
        if let child {
            load(child.name, conditional: conditional, at: offset)
        }
        let parts = module.split(separator: ".")
        guard publishesNames, let root = parts.first else { return }
        let local = alias ?? String(root)
        let importedBinding: Binding = child?.name == local && child?.isDirect == true ? .submodule : .unknown
        let previous = receiverValues[local] ?? (binding(local) == nil ? nil : .unknown)
        set(local, to: importedBinding, conditional: conditional, at: offset)
        let origin: MemberReceiverBindings.PythonImportBinding
        if alias != nil {
            origin = .namespace(module)
        } else {
            var prefixes = Set((1 ... parts.count).map { parts.prefix($0).joined(separator: ".") })
            if !conditional, case let .imported(.package(loaded)) = previous {
                prefixes.formUnion(loaded)
            }
            origin = .package(prefixes)
        }
        updateReceiver(local, to: importedValue(origin, conditional: conditional, after: previous), at: offset)
    }

    private func importedValue(
        _ origin: MemberReceiverBindings.PythonImportBinding,
        conditional: Bool,
        after previous: PythonReceiverNamespace.Value?
    ) -> PythonReceiverNamespace.Value {
        guard conditional, let previous else { return .imported(origin) }
        guard case let .imported(other) = previous else { return .unknown }
        return .imported(origin.joining(other))
    }

    private func directChild(of module: String) -> (name: String, isDirect: Bool)? {
        guard isPackage else { return nil }
        let dots = module.prefix { $0 == "." }
        let parts = module.dropFirst(dots.count).split(separator: ".")
        for index in parts.indices.reversed() {
            let prefix = dots + parts.prefix(index).joined(separator: ".")
            if !prefix.isEmpty, MemberImports.module(String(prefix), importedBy: path, is: path, family: .python) {
                return (String(parts[index]), index == parts.count - 1)
            }
        }
        return nil
    }

    private mutating func load(_ name: String, conditional: Bool, at offset: Int) {
        guard !loaded.contains(name) else { return }
        let value: Binding = maybeLoaded.contains(name) && binding(name) != .submodule ? .unknown : .submodule
        set(name, to: value, conditional: conditional, at: offset)
        if conditional {
            maybeLoaded.insert(name)
        } else {
            loaded.insert(name)
        }
    }

    private mutating func set(_ name: String, to value: Binding, conditional: Bool, at offset: Int) {
        let replaced = bindings[name]
        firstBindings[name] = min(firstBindings[name] ?? offset, offset)
        let prior = possibleCallables[name] ?? []
        var candidates = conditional ? prior : []
        if case let .callable(declaration) = value {
            candidates.insert(declaration)
        }
        if candidates != prior {
            possibleCallables[name] = candidates
            callableEvents[name, default: []].append((offset, candidates))
        }
        let binding = conditional && binding(name) != value ? Binding.unknown : value
        bindings[name] = binding
        if !conditional, case let .callable(declaration) = binding {
            updateReceiver(name, to: .callable(declaration), at: offset)
        } else if receiverValues[name] != nil {
            if !conditional, case let .nestedClass(declaration) = binding {
                updateReceiver(name, to: .localClass(PythonModuleClass(path: path, offset: declaration)), at: offset)
            } else {
                updateReceiver(name, to: .unknown, at: offset)
            }
        } else if case .nestedClass = replaced {
            switch binding {
            case .nestedClass, .callable: break
            // A class that a later binding may replace is no longer the value the name reads.
            case .submodule, .unknown: updateReceiver(name, to: .unknown, at: offset)
            }
        }
    }

    private mutating func updateReceiver(
        _ name: String, to value: PythonReceiverNamespace.Value, at offset: Int
    ) {
        if receiverValues[name] == value {
            return
        }
        receiverValues[name] = value
        let event = PythonReceiverNamespace.Event(offset: offset, value: value)
        if receiverEvents[name]?.last?.offset == offset {
            receiverEvents[name]?.removeLast()
        }
        receiverEvents[name, default: []].append(event)
    }

    func matchCaptures(in pattern: Node, text: String) -> [String] {
        PythonReceiverFlow.matchCaptures(
            pattern,
            kind: { $0.nodeType ?? "" },
            text: { spelling($0, in: text) ?? "" },
            children: { node in
                (0 ..< node.childCount).compactMap { index in
                    guard let child = node.child(at: index), child.isNamed, child.nodeType != "comment" else {
                        return nil
                    }
                    return (child, node.fieldNameForChild(at: index))
                }
            }
        )
    }

    func targets(in node: Node) -> [Node] {
        switch node.nodeType {
        case "assignment" where node.child(byFieldName: "right") == nil: []
        case "assignment", "augmented_assignment", "for_statement":
            node.child(byFieldName: "left").map { [$0] } ?? []
        case "named_expression":
            node.child(byFieldName: "name").map { [$0] } ?? []
        case "as_pattern_target", "delete_statement":
            children(node)
        default: []
        }
    }

    func names(in node: Node, text: String) -> [String] {
        var result: [String] = []
        var pending = [node]
        while let current = pending.popLast() {
            if current.nodeType == "identifier", let name = spelling(current, in: text) {
                result.append(name)
            } else if Self.patterns.contains(current.nodeType ?? "") {
                pending.append(contentsOf: children(current))
            }
        }
        return result
    }

    func children(_ node: Node) -> [Node] {
        (0 ..< node.namedChildCount).compactMap { node.namedChild(at: $0) }.filter { $0.nodeType != "comment" }
    }

    func spelling(_ node: Node?, in text: String) -> String? {
        guard let node, let range = Range(node.range, in: text) else { return nil }
        return String(text[range])
    }

    func wildcardMayReplaceBinding(at offset: Int, after binding: Int?) -> Bool {
        wildcardOffsets.last(where: { $0 <= offset }).map { $0 >= (binding ?? Int.min) } ?? false
    }

    static let conditional: Set<String> = [
        "if_statement", "for_statement", "while_statement", "try_statement", "with_statement", "match_statement",
        "conditional_expression", "boolean_operator", "list_comprehension", "dictionary_comprehension",
        "set_comprehension", "generator_expression"
    ]
    private static let patterns: Set<String> = [
        "pattern_list", "expression_list", "list_pattern", "tuple_pattern", "list_splat_pattern",
        "parenthesized_expression"
    ]
}

extension PythonPackageBindings {
    private func moduleCallees(of node: Node, text: String) -> [PythonCallableEffects] {
        guard node.nodeType == "call", let callee = node.child(byFieldName: "function"),
              callee.nodeType == "identifier", let name = spelling(callee, in: text)
        else { return [] }
        return (possibleCallables[name] ?? []).compactMap { definitions.callables[$0]?.effects }
    }

    private func readManagers(_ node: Node, conditional: Bool, pending: inout [Step]) {
        guard let clause = children(node).first(where: { $0.nodeType == "with_clause" }),
              let body = node.child(byFieldName: "body")
        else { return }
        let scope = node.range.location
        let isAsync = (0 ..< node.childCount).contains { node.child(at: $0)?.nodeType == "async" }
        pending.append(.leaveManagers(scope: scope, conditional: conditional, offset: NSMaxRange(node.range)))
        pending.append(.visit(body, conditional: true, publishesNames: true, executes: true))
        pending += children(clause).reversed().map {
            .enterManager($0, scope: scope, conditional: conditional, isAsync: isAsync)
        }
    }

    private mutating func enterManager(
        _ item: Node, scope: Int, conditional: Bool, isAsync: Bool, text: String, pending: inout [Step]
    ) {
        guard let value = item.child(byFieldName: "value") else { return }
        let alias = value.child(byFieldName: "alias")
        let operand = alias == nil ? value : children(value).first ?? value
        let kind: PythonExecutionKind = isAsync ? .asyncGenerator : .generator
        let callees = moduleCallees(of: operand, text: text)
        let phases = callees.reduce(into: [PythonExecutionKind: Set<String>]()) { phases, callee in
            if callee.kind == kind, let writes = callee.managerWrites {
                phases.merge(writes) { $0.union($1) }
            }
        }
        if let exits = phases[.managerExit], !exits.isEmpty {
            managerExits[scope, default: []].append(exits)
        }
        if let alias {
            pending.append(.visit(alias, conditional: true, publishesNames: true, executes: true))
        }
        if let entry = phases[.managerEnter], !entry.isEmpty {
            pending.append(.invalidate(entry, conditional: conditional, offset: NSMaxRange(operand.range)))
        }
        pending.append(.visit(operand, conditional: conditional, publishesNames: true, executes: true))
    }
}
