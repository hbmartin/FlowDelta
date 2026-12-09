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
}

struct PythonDeferredCall: Hashable {
    let writes: [PythonExecutionKind: Set<String>]
    let result: ReceiverTypeHint?
    var annotation: ReceiverTypeHint?

    var allWrites: Set<String> {
        writes.values.reduce(into: []) { $0.formUnion($1) }
    }

    func exposesResult(awaited: Bool) -> Bool {
        writes.keys.allSatisfy { $0.exposesResult(awaited: awaited) }
    }
}

struct PythonDefinitionFacts: Sendable {
    struct Callable: Sendable {
        let effects: PythonCallableEffects
        let decorator: String?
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
        var nodes = [root]
        while let wrapped = nodes.popLast() {
            let node = wrapped.child(byFieldName: "definition") ?? wrapped
            let body = node.child(byFieldName: "body")
            switch node.nodeType {
            case "function_definition" where body != nil:
                guard let body else { continue }
                let parameters = callableParameters(node.child(byFieldName: "parameters"), text: text)
                let isAsync = (0 ..< node.childCount).contains { node.child(at: $0)?.nodeType == "async" }
                let uses = callableBody(body, parameters: Set(parameters.map(\.name)), text: text)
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
                    usedParameters: uses.reads,
                    iteratorParameters: uses.iteratorReads
                )
                definitions.callables[node.range.location] = .init(effects: effects, decorator: decorator)
            case "class_definition" where body != nil:
                guard let body else { continue }
                let parameters = node.child(byFieldName: "superclasses").map(children) ?? []
                let base = parameters.count == 1 ? qualifiedBase(parameters[0], text: text) : nil
                definitions.classes[node.range.location] = .init(
                    base: base, members: classBindings(in: body, text: text)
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

    private struct CallableBody {
        var globals: Set<String> = []
        var writes: Set<String> = []
        var reads: Set<String> = []
        var iteratorReads: Set<String> = []
        var yields = false
    }

    private func callableBody(_ body: Node, parameters: Set<String>, text: String) -> CallableBody {
        var summary = CallableBody()
        var pending = [body]
        while let node = pending.popLast() {
            let declaration = node.child(byFieldName: "definition") ?? node
            if ["function_definition", "class_definition", "lambda"].contains(declaration.nodeType ?? "") {
                if let name = spelling(declaration.child(byFieldName: "name"), in: text) {
                    summary.writes.insert(name)
                }
                pending += children(node).filter { $0.nodeType == "decorator" }
                if let parameters = declaration.child(byFieldName: "parameters") {
                    pending += children(parameters).compactMap { $0.child(byFieldName: "value") }
                }
                if let bases = declaration.child(byFieldName: "superclasses") {
                    pending.append(bases)
                }
                continue
            }
            if node.nodeType == "global_statement" {
                summary.globals.formUnion(children(node).compactMap { spelling($0, in: text) })
            }
            if !parameters.isEmpty, node.nodeType == "identifier", let name = spelling(node, in: text),
               parameters.contains(name)
            {
                summary.reads.insert(name)
                if let parent = node.parent, parent.nodeType == "comparison_operator",
                   (0 ..< parent.childCount).allSatisfy({ index in
                       guard let child = parent.child(at: index) else { return true }
                       return child.isNamed || child.nodeType == "is" || child.nodeType == "is not"
                   })
                {
                    continue
                }
                summary.iteratorReads.insert(name)
            }
            if node.nodeType == "yield" {
                summary.yields = true
            }
            summary.writes.formUnion(targets(in: node).flatMap { names(in: $0, text: text) })
            summary.writes.formUnion(importedNames(of: node, text: text))
            pending.append(contentsOf: children(node))
        }
        return summary
    }

    private func isPropertyAccessor(_ node: Node, text: String) -> Bool {
        children(node).contains { decorator in
            guard decorator.nodeType == "decorator", let expression = children(decorator).first else { return false }
            if spelling(expression, in: text) == "property" {
                return true
            }
            let accessor = spelling(expression.child(byFieldName: "attribute"), in: text)
            return accessor == "getter" || accessor == "setter" || accessor == "deleter"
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
