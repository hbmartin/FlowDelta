import FlowDeltaCore
import FlowDeltaParse

/// Reads the names a Swift, TypeScript or JavaScript flow node defines and uses from its syntax.
///
/// A node's uses are the identifier leaves of its own syntax that it reads before defining them: a statement's whole
/// syntax, and only the header (``FlowHeaderSyntax``) of a decision, case or catch node. Argument labels, member
/// names after a dot, implicit members such as `.some`, object-literal and tuple keys, key paths and type names are
/// never uses. Closures read the names they capture and may define the outer names they assign. A `defer`
/// registration reads nothing; each copy of a `defer` body or `finally` clause reads that body. Structural nodes,
/// such as joins and dispatchers, have no facts.
struct SyntaxLexicalFacts {
    private let language: SourceLanguage
    private let syntaxByID: [StableID: SyntaxNode]
    private let parentByID: [StableID: SyntaxNode]

    init(entity: SourceEntity, language: SourceLanguage) {
        self.language = language
        let all = [entity.body] + entity.body.descendants
        syntaxByID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var parents: [StableID: SyntaxNode] = [:]
        for node in all {
            for child in node.children {
                parents[child.id] = node
            }
        }
        parentByID = parents
    }

    func facts(for node: FlowNode) -> LexicalFacts {
        guard node.hasDataFacts else { return .empty }
        var walker = LexicalWalker(language: language)
        if let synthesis = node.synthesis {
            if let owner = syntaxByID[synthesis.ownerSyntaxID] {
                walker.walkBody(ofDeferred: owner)
            }
            return walker.facts
        }
        if node.kind == .deferBlock {
            // Registering a `defer` runs none of its body.
            return .empty
        }
        let roots = FlowHeaderSyntax.outermost(node.syntaxIDs, syntaxByID: syntaxByID, parentByID: parentByID)
        switch node.kind {
        case .condition, .switchCase, .catchBlock:
            guard let construct = roots.first.map(construct(of:)) else { return .empty }
            walker.walkHeader(of: construct, roots: FlowHeaderSyntax.roots(of: construct, language: language))
        default:
            for root in roots {
                walker.walk(root)
            }
        }
        return walker.facts
    }

    /// The construct whose header `root` belongs to, or `root` itself when the node lists its construct.
    private func construct(of root: SyntaxNode) -> SyntaxNode {
        if let parent = parentByID[root.id],
           FlowHeaderSyntax.roots(of: parent, language: language).contains(where: { $0.id == root.id })
        {
            return parent
        }
        return root
    }
}

/// Collects the names Swift, TypeScript or JavaScript syntax defines and reads, in evaluation order.
struct LexicalWalker {
    let language: SourceLanguage
    private(set) var definitions: Set<String> = []
    private(set) var possibleDefinitions: Set<String> = []
    /// Uses that come before any definition of their name in evaluation order.
    private(set) var freeUses: Set<String> = []
    /// Definitions that declare a name, such as `let x = 1`, rather than assign one.
    private(set) var declarations: Set<String> = []

    var isSwift: Bool {
        language == .swift
    }

    var facts: LexicalFacts {
        let ignored = isSwift ? Self.swiftIgnoredNames : []
        func kept(_ names: Set<String>) -> Set<String> {
            names.filter { !ignored.contains($0) && !$0.hasPrefix("$") }
        }
        return LexicalFacts(
            definitions: kept(definitions),
            uses: kept(freeUses),
            declarations: kept(declarations),
            possibleDefinitions: kept(possibleDefinitions.subtracting(definitions))
        )
    }

    /// Swift parses these keywords as identifiers.
    private static let swiftIgnoredNames: Set<String> = ["_", "fallthrough"]

    mutating func walk(_ node: SyntaxNode) {
        if isSwift {
            walkSwift(node)
        } else {
            walkScript(node)
        }
    }

    mutating func walkHeader(of construct: SyntaxNode, roots: [SyntaxNode]) {
        if isSwift {
            walkSwiftHeader(of: construct, roots: roots)
        } else {
            walkScriptHeader(of: construct, roots: roots)
        }
    }

    /// Walks a construct met inside another node's syntax, such as an `if` in a closure: its header, then its bodies.
    mutating func walkConstruct(_ construct: SyntaxNode) {
        let roots = FlowHeaderSyntax.roots(of: construct, language: language)
        walkHeader(of: construct, roots: roots)
        let header = Set(roots.map(\.id))
        for child in construct.children where !header.contains(child.id) {
            walk(child)
        }
    }

    /// Walks the body a copy of a `defer` statement or `finally` clause runs, in the enclosing scope.
    mutating func walkBody(ofDeferred owner: SyntaxNode) {
        if isSwift {
            let suffix = owner.children.first { $0.kind == "call_suffix" }
            let closure = suffix?.children.first { $0.kind == "lambda_literal" }
            for statements in closure?.children ?? [] where statements.kind == "statements" {
                walk(statements)
            }
        } else if let body = owner.firstChild(fieldName: "body") {
            walk(body)
        }
    }

    mutating func use(_ name: String) {
        if !definitions.contains(name) {
            freeUses.insert(name)
        }
    }

    mutating func define(_ name: String, declaring: Bool = false) {
        definitions.insert(name)
        possibleDefinitions.remove(name)
        if declaring {
            declarations.insert(name)
        }
    }

    /// A name the node may or may not write, such as an `inout` argument.
    mutating func possiblyDefine(_ name: String) {
        if !definitions.contains(name) {
            possibleDefinitions.insert(name)
        }
    }

    /// Reads what a closure reads from the enclosing scope, and records the enclosing names it may assign. `inner`
    /// has already declared the closure's parameters.
    mutating func capture(_ inner: LexicalWalker) {
        for name in inner.freeUses.sorted() {
            use(name)
        }
        let assigned = inner.definitions.union(inner.possibleDefinitions).subtracting(inner.declarations)
        for name in assigned.sorted() {
            possiblyDefine(name)
        }
    }

    static func isTypeSyntax(_ node: SyntaxNode) -> Bool {
        node.kind.hasSuffix("_type") || typeKinds.contains(node.kind)
    }

    private static let typeKinds: Set<String> = [
        "type_annotation", "type_identifier", "nested_type_identifier", "type_arguments", "type_parameters",
        "type_constraints", "predefined_type", "type_predicate_annotation", "asserts_annotation",
        "omitting_type_annotation", "opting_type_annotation", "adding_type_annotation", "as_operator",
        "interface_declaration", "type_alias_declaration", "typealias_declaration"
    ]
}
