import FlowDeltaCore

/// Python definitions and the input names each assignment may depend on. The flow graph gives us
/// reaching definitions, and syntax distinguishes multiple outputs of one graph node.
struct CoReDefinitions {
    private struct Definition: Hashable {
        let node: StableID
        let name: String
    }

    private struct Writes {
        var inputs: [String: Set<String>] = [:]
        var uncertain = false

        mutating func define(_ name: String, using reads: Set<String>) {
            if inputs.updateValue(reads, forKey: name) != nil {
                uncertain = true
            }
        }
    }

    private let writes: [StableID: Writes]

    init(entity: SourceEntity, graph: ControlFlowGraph) {
        var syntax: [StableID: SyntaxNode] = [:]
        var header: [StableID: SyntaxNode] = [:]
        var pending = [entity.body]
        while let node = pending.popLast() {
            syntax[node.id] = node
            if node.kind == "for_statement" {
                for child in node.children where child.fieldName == "left" || child.fieldName == "right" {
                    header[child.id] = node
                }
            }
            pending += node.children
        }
        var writes: [StableID: Writes] = [:]
        writes[graph.entryID] = Writes(inputs: Dictionary(
            (entity.parameterNames ?? []).map { ($0, Set<String>()) },
            uniquingKeysWith: { first, _ in first }
        ))
        for node in graph.nodes where !node.isStructural {
            var result = Writes()
            var seen: Set<StableID> = []
            for id in node.syntaxIDs {
                guard let root = header[id] ?? syntax[id], seen.insert(root.id).inserted else { continue }
                Self.collect(root, into: &result)
            }
            writes[node.id] = result
        }
        self.writes = writes
    }

    func flows(
        from source: String,
        at sourceNodes: [StableID],
        to destination: String,
        at destinationNodes: [StableID],
        edges: [StableID: [DataFlowEdge]]
    ) -> Bool? {
        guard let first = resolve(source, in: sourceNodes), let last = resolve(destination, in: destinationNodes)
        else { return nil }
        var pending = [first]
        var visited: Set<Definition> = [first]
        var uncertain = false
        while let current = pending.popLast() {
            for edge in edges[current.node] ?? [] where edge.symbol == current.name {
                guard let use = writes[edge.use] else { continue }
                uncertain = uncertain || use.uncertain
                for (name, inputs) in use.inputs where inputs.contains(edge.symbol) {
                    let next = Definition(node: edge.use, name: name)
                    if next == last {
                        return true
                    }
                    if visited.insert(next).inserted {
                        pending.append(next)
                    }
                }
            }
        }
        return uncertain ? nil : false
    }

    private func resolve(_ name: String, in candidates: [StableID]) -> Definition? {
        guard !candidates.contains(where: { writes[$0]?.uncertain == true }) else { return nil }
        let matches = Set(candidates.filter { writes[$0]?.inputs[name] != nil })
        guard matches.count == 1, let node = matches.first else { return nil }
        return Definition(node: node, name: name)
    }

    private static func collect(_ node: SyntaxNode, into writes: inout Writes) {
        switch node.kind {
        case "assignment", "augmented_assignment", "named_expression", "for_statement":
            let left = node.firstChild(fieldName: node.kind == "named_expression" ? "name" : "left")
            var right = node.firstChild(fieldName: node.kind == "named_expression" ? "value" : "right")
            if let chained = right, chained.kind == "assignment" {
                collect(chained, into: &writes)
                right = assignmentValue(chained)
            }
            guard let left, let right else { return }
            let augmented = node.kind == "augmented_assignment"
            if node.kind == "for_statement", left.kind != "identifier" {
                writes.uncertain = true
            } else {
                record(left, value: right, augmented: augmented, into: &writes)
            }
        case "expression_statement", "parenthesized_expression", "expression_list":
            for child in node.children where child.isNamed {
                collect(child, into: &writes)
            }
        case "import_statement", "import_from_statement", "function_definition", "class_definition",
             "with_statement", "except_clause", "delete_statement":
            writes.uncertain = true
        default:
            // A named expression can also appear inside a test or a return expression.
            for child in node.children where child.kind == "named_expression" {
                collect(child, into: &writes)
            }
        }
    }

    private static func assignmentValue(_ assignment: SyntaxNode) -> SyntaxNode? {
        guard let right = assignment.firstChild(fieldName: "right") else { return nil }
        return right.kind == "assignment" ? assignmentValue(right) : right
    }

    private static func record(_ left: SyntaxNode, value: SyntaxNode, augmented: Bool, into writes: inout Writes) {
        if left.kind == "identifier" {
            var reads = namesRead(by: value)
            if augmented {
                reads.insert(left.text)
            }
            writes.define(left.text, using: reads)
            return
        }
        let patternKinds: Set = ["pattern_list", "list_pattern", "tuple_pattern"]
        let valueKinds: Set = ["expression_list", "list", "tuple"]
        let places = left.children.filter(\.isNamed)
        let values = value.children.filter(\.isNamed)
        guard !augmented, patternKinds.contains(left.kind), valueKinds.contains(value.kind),
              places.count == values.count, places.allSatisfy({ $0.kind == "identifier" }),
              values.allSatisfy({ $0.kind != "list_splat" })
        else {
            writes.uncertain = true
            return
        }
        for (name, value) in zip(places, values) {
            writes.define(name.text, using: namesRead(by: value))
        }
    }

    private static func namesRead(by root: SyntaxNode) -> Set<String> {
        var names: Set<String> = []
        var pending = [root]
        while let node = pending.popLast() {
            if node.kind == "identifier" {
                names.insert(node.text)
            } else {
                pending += node.children.filter { child in
                    child.isNamed && !(node.kind == "attribute" && child.fieldName == "attribute")
                        && !(node.kind == "keyword_argument" && child.fieldName == "name")
                }
            }
        }
        return names
    }
}
