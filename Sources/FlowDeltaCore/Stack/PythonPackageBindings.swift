import Foundation
import SwiftTreeSitter
import TreeSitterPython

/// Imports visible to receivers after a module loads, and package attributes installed by its initializer.
/// Only the first load of a package child implicitly writes the package attribute.
struct PythonPackageBindings: Sendable {
    enum Binding: Equatable, Sendable {
        case nestedClass(offset: Int)
        case submodule
        case unknown
    }

    private enum Step {
        case visit(Node, conditional: Bool, publishesNames: Bool)
        case publish(String, Binding, conditional: Bool)
    }

    private var bindings: [String: Binding] = [:]
    private(set) var receiverImports: [String: MemberReceiverBindings.PythonImportBinding] = [:]
    private var loaded: Set<String> = []
    private var maybeLoaded: Set<String> = []
    private var hasWildcardImport = false
    private let path: String
    private let isPackage: Bool

    static func byRevision(
        _ snapshots: [MemberIndex.Side: [String: SourceSnapshot]]
    ) -> [MemberIndex.Side: [String: Self]] {
        let baseSnapshots = snapshots[.base] ?? [:]
        let base = baseSnapshots.compactMapValues(Self.init(snapshot:))
        let target = (snapshots[.target] ?? [:]).reduce(into: [String: Self]()) { facts, entry in
            let old = baseSnapshots[entry.key]
            facts[entry.key] = if entry.value.language == old?.language, entry.value.text == old?.text {
                base[entry.key]
            } else {
                Self(snapshot: entry.value)
            }
        }
        return [.base: base, .target: target]
    }

    init?(snapshot: SourceSnapshot) {
        let isInitializer = snapshot.path.split(separator: "/").last == "__init__.py"
        guard snapshot.language == .python, isInitializer || snapshot.text.contains("import") else { return nil }
        let parser = Parser()
        guard (try? parser.setLanguage(Language(language: tree_sitter_python()))) != nil,
              let root = parser.parse(snapshot.text)?.rootNode, !root.hasError
        else { return nil }
        path = snapshot.path
        isPackage = isInitializer
        read(root, text: snapshot.text)
    }

    func binding(_ name: String) -> Binding? {
        bindings[name] ?? (hasWildcardImport ? .unknown : nil)
    }

    private mutating func read(_ root: Node, text: String) {
        var pending = children(root).reversed().map { Step.visit($0, conditional: false, publishesNames: true) }
        while let step = pending.popLast() {
            switch step {
            case let .publish(name, value, conditional):
                set(name, to: value, conditional: conditional)
            case let .visit(node, conditional, publishesNames):
                read(node, text: text, conditional: conditional, publishesNames: publishesNames, pending: &pending)
            }
        }
    }

    private mutating func read(
        _ node: Node, text: String, conditional: Bool, publishesNames: Bool, pending: inout [Step]
    ) {
        let declaration = node.child(byFieldName: "definition") ?? node
        switch declaration.nodeType {
        case "class_definition", "function_definition", "lambda":
            if publishesNames {
                let evaluated = children(node).filter { $0.nodeType == "decorator" }
                    + children(declaration).filter { ["parameters", "argument_list"].contains($0.nodeType ?? "") }
                readEvaluatedBindings(evaluated, text: text, conditional: conditional)
                if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                    let value: Binding = declaration.nodeType == "class_definition"
                        ? .nestedClass(offset: declaration.range.location) : .unknown
                    pending.append(.publish(name, value, conditional: conditional))
                }
            }
            if isPackage, declaration.nodeType == "class_definition",
               let body = declaration.child(byFieldName: "body")
            {
                pending.append(.visit(body, conditional: conditional, publishesNames: false))
            }
        case "import_statement", "import_from_statement":
            readImport(node, text: text, conditional: conditional, publishesNames: publishesNames)
        default:
            let nested = conditional || Self.conditional.contains(node.nodeType ?? "")
            if publishesNames {
                for target in targets(in: node) {
                    for name in names(in: target, text: text) {
                        set(name, to: .unknown, conditional: nested)
                    }
                }
            }
            pending.append(contentsOf: children(node).reversed().map {
                .visit(
                    $0,
                    conditional: $0.nodeType == "finally_clause" ? conditional : nested,
                    publishesNames: publishesNames
                )
            })
        }
    }

    private mutating func readEvaluatedBindings(_ roots: [Node], text: String, conditional: Bool) {
        var pending = roots
        while let node = pending.popLast() {
            if node.nodeType == "named_expression", let name = spelling(node.child(byFieldName: "name"), in: text) {
                set(name, to: .unknown, conditional: conditional)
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
        let source = spelling(node.child(byFieldName: "module_name"), in: text)
        let fromSelf = isPackage
            && source.map { MemberImports.module($0, importedBy: path, is: path, family: .python) } == true
        if let source, let child = directChild(of: source) {
            load(child.name, conditional: conditional)
        }
        if publishesNames, children(node).contains(where: { $0.nodeType == "wildcard_import" }) {
            hasWildcardImport = true
            bindings = bindings.mapValues { _ in .unknown }
            receiverImports.removeAll()
        }
        for index in 0 ..< node.childCount where node.fieldNameForChild(at: index) == "name" {
            guard let item = node.child(at: index),
                  let imported = spelling(item.child(byFieldName: "name") ?? item, in: text)
            else { continue }
            let alias = spelling(item.child(byFieldName: "alias"), in: text)
            if source == nil {
                readModule(imported, alias: alias, conditional: conditional, publishesNames: publishesNames)
            } else if fromSelf {
                // 'from . import child' can read an attribute already installed by the initializer.
                if binding(imported) == nil {
                    load(imported, conditional: conditional)
                }
                if publishesNames, let alias, alias != imported {
                    set(alias, to: .unknown, conditional: conditional)
                }
            } else if publishesNames, let source {
                let local = alias ?? imported
                set(local, to: .unknown, conditional: conditional)
                if !conditional {
                    receiverImports[local] = .symbol(module: source, member: imported)
                }
            }
        }
    }

    private mutating func readModule(
        _ module: String, alias: String?, conditional: Bool, publishesNames: Bool
    ) {
        let child = directChild(of: module)
        if let child {
            load(child.name, conditional: conditional)
        }
        let parts = module.split(separator: ".")
        guard publishesNames, let root = parts.first else { return }
        let local = alias ?? String(root)
        let binding: Binding = child?.name == local && child?.isDirect == true ? .submodule : .unknown
        let previous = receiverImports[local]
        set(local, to: binding, conditional: conditional)
        guard !conditional else { return }
        if alias != nil {
            receiverImports[local] = .namespace(module)
        } else {
            var prefixes = Set((1 ... parts.count).map { parts.prefix($0).joined(separator: ".") })
            if case let .package(loaded) = previous {
                prefixes.formUnion(loaded)
            }
            receiverImports[local] = .package(prefixes)
        }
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

    private mutating func load(_ name: String, conditional: Bool) {
        guard !loaded.contains(name) else { return }
        let value: Binding = maybeLoaded.contains(name) && binding(name) != .submodule ? .unknown : .submodule
        set(name, to: value, conditional: conditional)
        if conditional {
            maybeLoaded.insert(name)
        } else {
            loaded.insert(name)
        }
    }

    private mutating func set(_ name: String, to value: Binding, conditional: Bool) {
        bindings[name] = conditional && binding(name) != value ? .unknown : value
        receiverImports.removeValue(forKey: name)
    }

    private func targets(in node: Node) -> [Node] {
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

    private func names(in node: Node, text: String) -> [String] {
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

    private func children(_ node: Node) -> [Node] {
        (0 ..< node.namedChildCount).compactMap { node.namedChild(at: $0) }.filter { $0.nodeType != "comment" }
    }

    private func spelling(_ node: Node?, in text: String) -> String? {
        guard let node, let range = Range(node.range, in: text) else { return nil }
        return String(text[range])
    }

    private static let conditional: Set<String> = [
        "if_statement", "for_statement", "while_statement", "try_statement", "with_statement", "match_statement",
        "conditional_expression", "boolean_operator", "list_comprehension", "dictionary_comprehension",
        "set_comprehension", "generator_expression"
    ]
    private static let patterns: Set<String> = [
        "pattern_list", "expression_list", "list_pattern", "tuple_pattern", "list_splat_pattern",
        "parenthesized_expression"
    ]
}

/// Module imports are consulted after lexical lookup so parameters and locals can still shadow them.
package struct PythonReceiverNamespace: Sendable {
    private let imports: [String: MemberReceiverBindings.PythonImportBinding]

    package init() {
        imports = [:]
    }

    init(imports: [String: MemberReceiverBindings.PythonImportBinding]) {
        self.imports = imports
    }

    func binding(_ name: String) -> MemberReceiverBindings.Binding? {
        imports[name].map { origin in
            MemberReceiverBindings.Binding(
                hint: ReceiverTypeHint(),
                evidence: .known,
                from: 0,
                through: Int.max,
                scopeStart: nil,
                pythonImport: origin
            )
        }
    }
}
