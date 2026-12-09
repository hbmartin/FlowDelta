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

struct PythonCallableEffects: Hashable, Sendable {
    let kind: PythonExecutionKind
    var writes: Set<String>
    var annotatedResult: ReceiverTypeHint?
    var parameters: [String] = []
    var usedParameters: Set<String> = []
}

struct PythonDeferredCall: Hashable {
    let effects: PythonCallableEffects
    let result: ReceiverTypeHint?
}

struct PythonDefinitionFacts: Sendable {
    struct Callable: Sendable {
        let effects: PythonCallableEffects
        let decorator: String?
    }

    struct Class: Sendable {
        let base: String?
        let shadowingMembers: Set<String>
    }

    var callables: [Int: Callable] = [:]
    var classes: [Int: Class] = [:]
}

extension PythonPackageBindings {
    mutating func readDefinitions(in root: Node, text: String) {
        var nodes = [root]
        while let wrapped = nodes.popLast() {
            let node = wrapped.child(byFieldName: "definition") ?? wrapped
            let body = node.child(byFieldName: "body")
            switch node.nodeType {
            case "function_definition" where body != nil:
                guard let body else { continue }
                let parameters: [String] = node.child(byFieldName: "parameters").map { parameterList in
                    children(parameterList).compactMap { parameter in
                        let name = parameter.child(byFieldName: "name")
                            ?? (parameter.nodeType == "identifier" ? parameter : children(parameter).first)
                        return spelling(name, in: text).flatMap { MemberReferences.isIdentifier($0) ? $0 : nil }
                    }
                } ?? []
                let isAsync = (0 ..< node.childCount).contains { node.child(at: $0)?.nodeType == "async" }
                let uses = callableBody(body, text: text)
                let kind: PythonExecutionKind = if uses.yields {
                    isAsync ? .asyncGenerator : .generator
                } else {
                    isAsync ? .coroutine : .synchronous
                }
                let decorators = children(wrapped).filter { $0.nodeType == "decorator" }
                let decorator = decorators.count == 1
                    ? children(decorators[0]).first.flatMap {
                        $0.nodeType == "identifier" ? spelling($0, in: text) : nil
                    } : nil
                let effects = PythonCallableEffects(
                    kind: kind,
                    writes: uses.globals.intersection(uses.writes),
                    annotatedResult: node.child(byFieldName: "return_type").map {
                        ReceiverTypeHint.read(typeTokens(in: $0, text: text), language: .python)
                    },
                    parameters: parameters,
                    usedParameters: Set(parameters).intersection(uses.reads)
                )
                definitions.callables[node.range.location] = .init(effects: effects, decorator: decorator)
            case "class_definition" where body != nil:
                guard let body else { continue }
                let parameters = node.child(byFieldName: "superclasses").map(children) ?? []
                let base = parameters.count == 1 ? qualifiedBase(parameters[0], text: text) : nil
                definitions.classes[node.range.location] = .init(
                    base: base, shadowingMembers: classBindings(in: body, text: text)
                )
            default:
                nodes.append(contentsOf: children(node))
                continue
            }
            if let body {
                nodes.append(contentsOf: children(body))
            }
        }
    }

    private func callableBody(_ body: Node, text: String)
        -> (globals: Set<String>, writes: Set<String>, reads: Set<String>, yields: Bool)
    {
        var globals: Set<String> = []
        var writes: Set<String> = []
        var reads: Set<String> = []
        var yields = false
        var pending = [body]
        while let node = pending.popLast() {
            let declaration = node.child(byFieldName: "definition") ?? node
            if ["function_definition", "class_definition", "lambda"].contains(declaration.nodeType ?? "") {
                if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                    writes.insert(name)
                }
                continue
            }
            if node.nodeType == "global_statement" {
                globals.formUnion(children(node).compactMap { spelling($0, in: text) })
            }
            if node.nodeType == "identifier", let name = spelling(node, in: text) {
                reads.insert(name)
            }
            if node.nodeType == "yield" {
                yields = true
            }
            writes.formUnion(targets(in: node).flatMap { names(in: $0, text: text) })
            writes.formUnion(importedNames(of: node, text: text))
            pending.append(contentsOf: children(node))
        }
        return (globals, writes, reads, yields)
    }

    private func classBindings(in body: Node, text: String) -> Set<String> {
        var bindings: Set<String> = []
        var pending = [body]
        while let node = pending.popLast() {
            let declaration = node.child(byFieldName: "definition") ?? node
            switch declaration.nodeType {
            case "function_definition", "lambda":
                continue
            case "class_definition":
                if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                    bindings.insert(name)
                }
            default:
                bindings.formUnion(targets(in: node).flatMap { names(in: $0, text: text) })
                bindings.formUnion(importedNames(of: node, text: text))
                pending.append(contentsOf: children(node))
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
