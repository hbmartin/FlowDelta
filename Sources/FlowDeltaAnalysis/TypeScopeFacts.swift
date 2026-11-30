import FlowDeltaCore

struct LexicalTypeScope: Sendable {
    var parameters: Set<String> = []
    var enclosingExtension: Int?

    var estimatedCost: Int {
        parameters.reduce(32) { $0 + 32 + $1.utf8.count }
    }
}

struct SwiftScopeDeclaration: Sendable {
    let name: String
    let scope: LexicalTypeScope
    let isConditional: Bool

    var estimatedCost: Int {
        64 + name.utf8.count + scope.estimatedCost
    }
}

/// Syntax-independent scope facts from one target snapshot.
struct TypeScopeFacts: Sendable {
    private static let swiftMemberContainers: Set<String> = ["source_file", "class_body", "enum_class_body"]

    var bodies: [StableID: LexicalTypeScope] = [:]
    var extensions: [Int: SwiftScopeDeclaration] = [:]
    var nominals: [Int: SwiftScopeDeclaration] = [:]

    init(in root: SyntaxNode, language: SourceLanguage, requestedBodies: Set<StableID>) {
        var facts = TypeScopeFacts()
        func visit(_ node: SyntaxNode, in context: Context) {
            if requestedBodies.contains(node.id) {
                facts.bodies[node.id] = context.scope
            }
            var children = context
            children.scope.parameters.formUnion(TypeParameterScope.parameters(of: node, language: language))
            if language == .swift {
                facts.collectSwiftDeclaration(node, in: context, children: &children)
            }
            var conditionDepth = 0
            for child in node.children {
                var childContext = children
                if language == .swift {
                    conditionDepth = Self.compilationDepth(after: child, prior: conditionDepth)
                    childContext.isConditional = children.isConditional || conditionDepth > 0
                    if !Self.swiftMemberContainers.contains(node.kind), child.fieldName != "body" {
                        childContext.swiftContainer = nil
                    }
                }
                childContext.scope.parameters = TypeParameterScope.parameters(
                    for: child, in: node, inheriting: children.scope.parameters, language: language
                )
                visit(child, in: childContext)
            }
        }
        visit(root, in: Context(swiftContainer: ""))
        self = facts
    }

    var estimatedCost: Int {
        bodies.reduce(0) { $0 + 48 + $1.key.rawValue.utf8.count + $1.value.estimatedCost }
            + extensions.values.reduce(0) { $0 + $1.estimatedCost }
            + nominals.values.reduce(0) { $0 + $1.estimatedCost }
    }

    private init() {}

    private mutating func collectSwiftDeclaration(_ node: SyntaxNode, in current: Context, children: inout Context) {
        guard let container = current.swiftContainer,
              node.kind == "class_declaration" || node.kind == "protocol_declaration",
              let nameNode = node.firstChild(fieldName: "name"), !nameNode.hasError, !nameNode.isMissing
        else {
            if !Self.swiftMemberContainers.contains(node.kind) {
                children.swiftContainer = nil
            }
            return
        }
        let name = nameNode.text.split(whereSeparator: \.isWhitespace).joined()
        let offset = nameNode.range.start.utf8Offset
        if node.firstChild(fieldName: "declaration_kind")?.text == "extension" {
            extensions[offset] = SwiftScopeDeclaration(
                name: name,
                scope: current.scope,
                isConditional: current.isConditional
            )
            children.scope.enclosingExtension = offset
            children.swiftContainer = name
        } else {
            let qualified = container.isEmpty ? name : "\(container).\(name)"
            nominals[offset] = SwiftScopeDeclaration(
                name: qualified, scope: children.scope, isConditional: current.isConditional
            )
            children.swiftContainer = qualified
        }
    }

    private static func compilationDepth(after node: SyntaxNode, prior depth: Int) -> Int {
        guard node.kind == "directive" else { return depth }
        switch node.children.first?.kind {
        case "#if": return depth + 1
        case "#endif": return max(0, depth - 1)
        default: return depth
        }
    }

    private struct Context {
        var scope = LexicalTypeScope()
        var isConditional = false
        var swiftContainer: String?
    }
}
