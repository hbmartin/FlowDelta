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

    private var bindings: [String: Binding] = [:]
    private var firstBindings: [String: Int] = [:]
    private var firstWildcard: Int?
    private var wildcardOffsets: [Int] = []
    private(set) var possibleCallables: [String: Set<Int>] = [:]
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
    let isPackage: Bool

    private init(path: String, isPackage: Bool, definitions: PythonDefinitionFacts) {
        self.path = path
        self.isPackage = isPackage
        self.definitions = definitions
    }

    /// Each Python file's bindings on each side, by the bytes of its path. A target file whose text is its base
    /// file's shares the base file's bindings.
    static func byRevision(
        _ snapshots: [MemberIndex.Side: [ExactPath: SourceSnapshot]]
    ) -> [MemberIndex.Side: [ExactPath: Self]] {
        let baseSnapshots = snapshots[.base] ?? [:]
        let base = baseSnapshots.compactMapValues(\.pythonFacts)
        let target = (snapshots[.target] ?? [:]).reduce(into: [ExactPath: Self]()) { facts, entry in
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
        self.init(path: snapshot.path, isPackage: isInitializer, definitions: .init())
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
        // A broken module statement makes the names it may bind unknown, so they keep no earlier value.
        let bindingStatements = children(root)
        read(bindingStatements, text: snapshot.text, applyingEffects: false)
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
            self = Self(path: path, isPackage: isPackage, definitions: definitions)
            read(bindingStatements, text: snapshot.text, applyingEffects: true)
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

    mutating func readImport(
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

    mutating func set(_ name: String, to value: Binding, conditional: Bool, at offset: Int) {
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
