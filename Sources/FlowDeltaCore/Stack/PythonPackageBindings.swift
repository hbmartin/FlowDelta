import Foundation
import SwiftTreeSitter
import TreeSitterPython

/// The bindings installed by an analyzed package initializer, including attributes installed by
/// loading its children. Only first loads in the initializer are evidence of an implicit write.
struct PythonPackageBindings: Sendable {
    enum Binding: Equatable, Sendable {
        case nestedClass(offset: Int)
        case submodule
        case unknown
    }

    private var bindings: [String: Binding] = [:]
    private var loaded: Set<String> = []
    private var maybeLoaded: Set<String> = []
    private var hasWildcardImport = false
    private let path: String

    init?(snapshot: SourceSnapshot) {
        let parser = Parser()
        guard (try? parser.setLanguage(Language(language: tree_sitter_python()))) != nil,
              let root = parser.parse(snapshot.text)?.rootNode, !root.hasError
        else { return nil }
        path = snapshot.path
        read(root, text: snapshot.text)
    }

    func binding(_ name: String) -> Binding? {
        bindings[name] ?? (hasWildcardImport ? .unknown : nil)
    }

    private mutating func read(_ root: Node, text: String) {
        var pending = children(root).reversed().map { ($0, false) }
        while let (node, conditional) = pending.popLast() {
            let declaration = node.child(byFieldName: "definition") ?? node
            switch declaration.nodeType {
            case "class_definition", "function_definition", "lambda":
                if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                    let value: Binding = declaration.nodeType == "class_definition"
                        ? .nestedClass(offset: declaration.range.location) : .unknown
                    // Decorator/default expressions execute before publishing the new binding.
                    let evaluated = children(node).filter { $0.nodeType == "decorator" }
                        + children(declaration).filter { ["parameters", "argument_list"].contains($0.nodeType ?? "") }
                    readEvaluatedBindings(evaluated, text: text, conditional: conditional)
                    set(name, to: value, conditional: conditional)
                } else if let parameters = declaration.child(byFieldName: "parameters") {
                    readEvaluatedBindings([parameters], text: text, conditional: conditional)
                }
            case "import_statement", "import_from_statement":
                readImport(node, text: text, conditional: conditional)
            default:
                let nested = conditional || Self.conditional.contains(node.nodeType ?? "")
                for target in targets(in: node) {
                    for name in names(in: target, text: text) {
                        set(name, to: .unknown, conditional: nested)
                    }
                }
                pending.append(contentsOf: children(node).reversed().map { ($0, nested) })
            }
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

    private mutating func readImport(_ node: Node, text: String, conditional: Bool) {
        let source = spelling(node.child(byFieldName: "module_name"), in: text)
        let fromSelf = source.map { MemberImports.module($0, importedBy: path, is: path, family: .python) } == true
        if let source, let child = directChild(of: source) {
            load(child.name, conditional: conditional)
        }
        if children(node).contains(where: { $0.nodeType == "wildcard_import" }) {
            hasWildcardImport = true
            bindings = bindings.mapValues { _ in .unknown }
        }
        for index in 0 ..< node.childCount where node.fieldNameForChild(at: index) == "name" {
            guard let item = node.child(at: index),
                  let imported = spelling(item.child(byFieldName: "name") ?? item, in: text)
            else { continue }
            let alias = spelling(item.child(byFieldName: "alias"), in: text)
            if source == nil {
                let child = directChild(of: imported)
                if let child {
                    load(child.name, conditional: conditional)
                }
                let local = alias ?? imported.split(separator: ".").first.map(String.init) ?? imported
                let value: Binding = child?.name == local && child?.isDirect == true ? .submodule : .unknown
                set(local, to: value, conditional: conditional)
            } else if fromSelf {
                // 'from . import child' can read an attribute already installed by the initializer.
                if binding(imported) == nil {
                    load(imported, conditional: conditional)
                }
                if let alias, alias != imported {
                    set(alias, to: .unknown, conditional: conditional)
                }
            } else {
                set(alias ?? imported, to: .unknown, conditional: conditional)
            }
        }
    }

    private func directChild(of module: String) -> (name: String, isDirect: Bool)? {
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
