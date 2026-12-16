import Foundation
import SwiftTreeSitter
import TreeSitterRust

package extension RustModules {
    struct FileFacts: Sendable {
        package var imports: [Import] = []
        var anonymousImports: [Import] = []
        var lexicalBlocks: [Range<Int>] = []
        var nominalSizing: [Int: NominalSizing] = [:]
        var sizing = SizingFacts()
        var anonymousExports: [Import] = []
        package var globs: [Glob] = []
        var exports: [Import] = []
        var exportGlobs: [Glob] = []
        var traitGlobs: [Glob] = []
        var valuePaths: [[String]] = []
        var valueBindings: [ValueBinding] = []
        var arrayLengths: [ArrayLengthConstant] = []
        var typePaths: [[String]] = []
        var associatedTypes: [AssociatedType] = []
        /// External modules by their enclosing inline path, including the module's own name.
        package var externalModules: [[String]] = []
        package var declaredModules: [[String]] = []
        var unconditionalModules: [[String]] = []
        var modulePaths: [ModulePathOverride] = []
        /// Whether an inner `#![cfg(...)]` or `#![cfg_attr(...)]` gates the whole file.
        var isConditional = false
        var prelude = PreludeAttributes()
        package var macros: [Macro] = []
        package var signatures: [Int: CallableSignature] = [:]
    }

    struct CallableSignature: Equatable, Sendable {
        package let parameterCount: Int
        package let takesReceiver: Bool
        let result: String?
        let typeParameters: Set<String>
        package let receiverIndirections: [String]?
        package let explicitReceiver: String?
        let implementation: ImplHeader?
        let methodBounds: Set<ImplBound>
        let dispatchBounds: Set<ImplBound>
        let methodParameters: Set<String>

        package var implementationOffset: Int? {
            implementation?.offset
        }
    }

    struct ImplHeader: Hashable, Sendable {
        let offset: Int
        let owner: String
        let typeParameters: Set<String>
        let bounds: Set<ImplBound>
    }

    struct ImplBound: Hashable, Sendable {
        let subject: String
        let bound: String
    }

    struct AssociatedType: Equatable, Sendable {
        let module: [String]
        let offset: Int
        let owner: String
        let trait: String
        let name: String
        let target: String
        let typeParameters: Set<String>
    }

    struct Macro: Sendable {
        package let name: String
        package let module: [String]
        package let scope: Range<Int>?
        package let visibleAfter: Int
    }

    static func moduleDeclarations(in text: String) -> ModuleDeclarations? {
        facts(in: text).map { declarations(from: $0) }
    }

    internal static func declarations(from facts: FileFacts?) -> ModuleDeclarations {
        ModuleDeclarations(
            external: facts?.externalModules ?? [],
            declared: facts?.declaredModules ?? [],
            unconditional: facts?.unconditionalModules,
            modulePaths: facts.flatMap { $0.modulePaths.isEmpty ? nil : $0.modulePaths },
            conditional: facts?.isConditional == true ? true : nil,
            exports: facts.flatMap { $0.exports.isEmpty ? nil : $0.exports },
            exportGlobs: facts.flatMap { $0.exportGlobs.isEmpty ? nil : $0.exportGlobs },
            traitGlobs: facts.flatMap { $0.traitGlobs.isEmpty ? nil : $0.traitGlobs },
            imports: facts.flatMap { $0.imports.isEmpty ? nil : $0.imports.filter { $0.scope == nil } },
            anonymousImports: facts.flatMap {
                $0.anonymousImports.isEmpty ? nil : $0.anonymousImports.filter { $0.scope == nil }
            },
            anonymousExports: facts.flatMap { $0.anonymousExports.isEmpty ? nil : $0.anonymousExports },
            globs: facts.flatMap { $0.globs.isEmpty ? nil : $0.globs.filter { $0.scope == nil } },
            valuePaths: facts.flatMap { $0.valuePaths.isEmpty ? nil : $0.valuePaths },
            valueBindings: facts?.valueBindings,
            arrayLengths: facts.flatMap { $0.arrayLengths.isEmpty ? nil : $0.arrayLengths.filter { $0.scope == nil } },
            typePaths: facts.flatMap { $0.typePaths.isEmpty ? nil : $0.typePaths }
        ).with(prelude: facts?.prelude)
    }

    static func identifier(_ spelling: String) -> String {
        spelling.hasPrefix("r#") ? String(spelling.dropFirst(2)) : spelling
    }

    static func imports(in text: String) -> (names: [Import], globs: [Glob]) {
        let facts = facts(in: text)
        return (facts?.imports ?? [], facts?.globs ?? [])
    }

    internal static func facts(in text: String) -> FileFacts? {
        let parser = Parser()
        guard (try? parser.setLanguage(Language(language: tree_sitter_rust()))) != nil,
              let root = parser.parse(text)?.rootNode
        else { return nil }
        return facts(in: text, from: root)
    }

    internal static func facts(in text: String, from root: Node) -> FileFacts? {
        RustFileSyntax(text: text).read(root)?.readingPrelude(of: root, in: text)
    }
}

extension RustModules {
    package static func configurationGatesItem(_ item: SyntaxNode) -> Bool {
        guard item.kind == "attribute_item", let attribute = item.children.first(where: { $0.kind == "attribute" })
        else { return false }
        let name = attribute.children.first { $0.isNamed && !$0.kind.hasSuffix("comment") }?.text
        return configurationGatesItem(
            name.map(identifier),
            arguments: attribute.firstChild(fieldName: "arguments"),
            children: \.children,
            kind: \.kind,
            spelling: { identifier($0.text) }
        )
    }

    /// A cfg_attr only gates its item if one of the attributes it applies is a cfg.
    fileprivate static func configurationGatesItem<Token>(
        _ name: String?,
        arguments: Token?,
        children: (Token) -> [Token],
        kind: (Token) -> String,
        spelling: (Token) -> String?
    ) -> Bool {
        if name == "cfg" {
            return true
        }
        guard name == "cfg_attr", let arguments else { return false }
        var pending = [arguments]
        while let list = pending.popLast() {
            let tokens = children(list).filter { !kind($0).hasSuffix("comment") }
            for index in tokens.indices.dropLast(2) where kind(tokens[index]) == "," {
                let arguments = tokens[index + 2]
                guard kind(arguments) == "token_tree" else { continue }
                switch spelling(tokens[index + 1]) {
                case "cfg": return true
                case "cfg_attr": pending.append(arguments)
                default: break
                }
            }
        }
        return false
    }
}

private struct RustFileSyntax {
    private struct Location {
        var module: [String] = []
        var scope: Range<Int>?
        var conditionalModule = false
    }

    private struct UsePath {
        var segments: [String] = []
        var absolute = false

        func appending(_ path: Self) -> Self {
            Self(segments: segments + path.segments, absolute: absolute || path.absolute)
        }
    }

    let text: NSString

    init(text: String) {
        self.text = text as NSString
    }

    func read(_ root: Node) -> RustModules.FileFacts? {
        var facts = RustModules.FileFacts()
        var remaining = AnalysisLimits.default.maximumSyntaxNodesPerFile
        var pending = [(node: root, location: Location())]
        while let (node, entered) = pending.popLast() {
            guard remaining > 0 else { return nil }
            remaining -= 1
            let location = innerCondition(node, at: entered, into: &facts)
            if let next = node.nextNamedSibling {
                pending.append((next, location))
            }
            var children = location
            switch node.nodeType {
            case "mod_item":
                if let body = recordModule(node, at: location, into: &facts) {
                    pending.append(body)
                }
                continue
            case "block":
                let range = node.range.location ..< NSMaxRange(node.range)
                children.scope = range
                facts.lexicalBlocks.append(range)
            case "token_tree", "attribute_item", "inner_attribute_item", "ERROR":
                continue
            default:
                break
            }
            if ["use_declaration", "extern_crate_declaration", "macro_definition"].contains(node.nodeType ?? "") {
                guard record(node, location: location, remaining: &remaining, into: &facts) else { return nil }
                continue
            }
            _ = record(node, location: location, remaining: &remaining, into: &facts)
            if let child = node.namedChild(at: 0) {
                pending.append((child, children))
            }
        }
        return facts
    }

    private func recordModule(
        _ node: Node, at location: Location, into facts: inout RustModules.FileFacts
    ) -> (node: Node, location: Location)? {
        guard let name = spelling(node.child(byFieldName: "name")) else { return nil }
        var children = location
        children.module.append(name)
        facts.declaredModules.append(children.module)
        children.scope = nil
        children.conditionalModule = location.conditionalModule || hasConditionalAttribute(node)
        if let path = modulePathAttribute(node) {
            facts.modulePaths.append(.init(module: children.module, path: path))
        }
        if let body = node.child(byFieldName: "body") {
            return (body, children)
        }
        facts.externalModules.append(children.module)
        if !children.conditionalModule {
            facts.unconditionalModules.append(children.module)
        }
        return nil
    }

    private func modulePathAttribute(_ node: Node) -> String? {
        var previous = node.previousNamedSibling
        var path: String?
        while let sibling = previous,
              ["attribute_item", "line_comment", "block_comment"].contains(sibling.nodeType ?? "")
        {
            if sibling.nodeType == "attribute_item", let attribute = sibling.namedChild(at: 0),
               spelling(attribute.namedChild(at: 0)) == "path", let value = attribute.child(byFieldName: "value")
            {
                path = literalPath(value) ?? ""
            }
            previous = sibling.previousNamedSibling
        }
        return path
    }

    private func literalPath(_ node: Node) -> String? {
        let literal = text.substring(with: node.range)
        switch node.nodeType {
        case "raw_string_literal":
            guard let open = literal.firstIndex(of: "\""), let close = literal.lastIndex(of: "\""), open < close
            else { return nil }
            return String(literal[literal.index(after: open) ..< close])
        case "string_literal":
            // Ordinary unescaped paths (including Unicode) use the literal value directly.
            let contents = String(literal.dropFirst().dropLast())
            guard contents.contains("\\") else { return contents }
            return try? JSONDecoder().decode(String.self, from: Data(literal.utf8))
        default:
            return nil
        }
    }

    private func hasConditionalAttribute(_ node: Node) -> Bool {
        var previous = node.previousNamedSibling
        while let sibling = previous,
              ["attribute_item", "line_comment", "block_comment"].contains(sibling.nodeType ?? "")
        {
            if sibling.nodeType == "attribute_item", gatesItsItem(sibling) {
                return true
            }
            previous = sibling.previousNamedSibling
        }
        return false
    }

    private func gatesItsItem(_ item: Node) -> Bool {
        guard let attribute = item.namedChild(at: 0) else { return false }
        return RustModules.configurationGatesItem(
            spelling(attribute.namedChild(at: 0)),
            arguments: attribute.child(byFieldName: "arguments"),
            children: { node in
                var children: [Node] = []
                node.enumerateChildren { children.append($0) }
                return children
            },
            kind: { $0.nodeType ?? "" },
            spelling: { spelling($0) }
        )
    }

    /// The location of the items after a node. An inner `#![cfg(...)]` gates the file, the inline module or the
    /// other item it is in, like the same attribute written outside that item.
    private func innerCondition(_ node: Node, at location: Location, into facts: inout RustModules.FileFacts)
        -> Location
    {
        guard node.nodeType == "inner_attribute_item", gatesItsItem(node) else { return location }
        if node.parent?.nodeType == "source_file" {
            facts.isConditional = true
        }
        var gated = location
        gated.conditionalModule = true
        return gated
    }

    private func record(
        _ node: Node, location: Location, remaining: inout Int, into facts: inout RustModules.FileFacts
    ) -> Bool {
        recordItemNamespace(node, in: location.module, into: &facts)
        RustModules.recordSizing(
            of: node,
            in: location.module,
            block: location.scope,
            written: written,
            gatesField: gatesItsItem,
            gatesItem: hasConditionalAttribute,
            into: &facts
        )
        switch node.nodeType {
        case "use_declaration":
            return recordUse(node, at: location, remaining: &remaining, into: &facts)
        case "extern_crate_declaration":
            if let name = spelling(node.child(byFieldName: "name")) {
                let local = spelling(node.child(byFieldName: "alias")) ?? name
                addImport(UsePath(segments: [name], absolute: true), as: local, at: location, into: &facts)
            }
            return true
        case "function_item", "function_signature_item":
            if let signature = signature(of: node, remaining: &remaining) {
                let body = node.child(byFieldName: "body") ?? node
                facts.signatures[body.range.location] = signature
            }
        case "const_item":
            if let name = node.child(byFieldName: "name"),
               let value = node.child(byFieldName: "value"),
               node.parent?.parent?.nodeType != "impl_item", node.parent?.parent?.nodeType != "trait_item"
            {
                facts.arrayLengths.append(.init(
                    path: location.module + [RustModules.identifier(written(name))],
                    offset: node.range.location,
                    scope: location.scope,
                    literal: RustModules.arrayLengthLiteral(written(value))
                ))
            }
        case "type_item":
            if let impl = node.parent?.parent, impl.nodeType == "impl_item",
               let owner = impl.child(byFieldName: "type"), let trait = impl.child(byFieldName: "trait"),
               let name = node.child(byFieldName: "name"), let target = node.child(byFieldName: "type")
            {
                facts.associatedTypes.append(.init(
                    module: location.module,
                    offset: node.range.location,
                    owner: written(owner),
                    trait: written(trait),
                    name: written(name),
                    target: written(target),
                    typeParameters: typeParameters(of: impl)
                ))
            }
        case "macro_definition":
            if let name = spelling(node.child(byFieldName: "name")) {
                facts.macros.append(RustModules.Macro(
                    name: name, module: location.module, scope: location.scope, visibleAfter: NSMaxRange(node.range)
                ))
            }
            return true
        default:
            break
        }
        return true
    }

    private func recordUse(
        _ node: Node, at location: Location, remaining: inout Int, into facts: inout RustModules.FileFacts
    ) -> Bool {
        let importsStart = facts.imports.count
        let globsStart = facts.globs.count
        let anonymousStart = facts.anonymousImports.count
        if let argument = node.child(byFieldName: "argument"),
           !readUse(argument, at: location, remaining: &remaining, into: &facts)
        {
            return false
        }
        if location.scope == nil {
            let modifier = node.namedChild(at: 0).flatMap { $0.nodeType == "visibility_modifier" ? $0 : nil }
            let visibility = useVisibility(modifier)
            facts.traitGlobs.append(contentsOf: facts.globs.dropFirst(globsStart).map { entry in
                var tagged = entry
                tagged.visibility = visibility
                return tagged
            })
            facts.anonymousExports.append(contentsOf: facts.anonymousImports.dropFirst(anonymousStart).map { entry in
                var tagged = entry
                tagged.visibility = visibility
                return tagged
            })
            if modifier != nil {
                facts.exports.append(contentsOf: facts.imports.dropFirst(importsStart).map { entry in
                    var tagged = entry
                    tagged.visibility = visibility
                    return tagged
                })
                facts.exportGlobs.append(contentsOf: facts.globs.dropFirst(globsStart))
            }
        }
        return true
    }

    private func useVisibility(_ modifier: Node?) -> RustModules.UseVisibility {
        guard let modifier else { return .restricted(["self"]) }
        // In restricted visibility the first named child is the path (or the crate/self/super keyword).
        var path = modifier.namedChild(at: 0)
        while let node = path, node.nodeType?.hasSuffix("comment") == true {
            path = node.nextNamedSibling
        }
        if let path, !path.isMissing {
            return .restricted(RustModules.pathSegments(written(path)))
        }
        return modifier.childCount == 1 ? .unrestricted : .restricted([])
    }

    private func recordItemNamespace(_ node: Node, in module: [String], into facts: inout RustModules.FileFacts) {
        guard let parent = node.parent, parent.nodeType == "source_file" || parent.parent?.nodeType == "mod_item",
              let name = node.child(byFieldName: "name")
        else { return }
        let path = module + [RustModules.identifier(written(name))]
        let modifier = node.namedChild(at: 0).flatMap { $0.nodeType == "visibility_modifier" ? $0 : nil }
        let binding = RustModules.ValueBinding(path: path, visibility: useVisibility(modifier))
        switch node.nodeType {
        case "function_item", "const_item", "static_item":
            facts.valuePaths.append(path)
            facts.valueBindings.append(binding)
        case "macro_definition":
            facts.valuePaths.append(path)
        case "struct_item":
            facts.typePaths.append(path)
            if node.child(byFieldName: "body")?.nodeType != "field_declaration_list" {
                facts.valueBindings.append(binding)
            }
        case "enum_item", "union_item", "trait_item", "type_item":
            facts.typePaths.append(path)
        default: break
        }
    }

    private func signature(of node: Node, remaining: inout Int) -> RustModules.CallableSignature? {
        guard let parameters = node.child(byFieldName: "parameters") else { return nil }
        var parameter = parameters.namedChild(at: 0)
        var count = 0
        var receiver = false
        var receiverIndirections: [String]?
        var explicitReceiver: String?
        while let current = parameter {
            guard remaining > 0 else { return nil }
            remaining -= 1
            if current.nodeType == "self_parameter" || current.child(byFieldName: "pattern")?.nodeType == "self" {
                receiver = true
                if let type = current.child(byFieldName: "type") {
                    let spelling = written(type)
                    if RustModules.receiverPointee(spelling) == "Self" {
                        receiverIndirections = RustModules.receiverIndirections(spelling)
                    } else {
                        explicitReceiver = spelling
                    }
                } else if current.nodeType == "self_parameter" {
                    receiverIndirections = shorthandReceiver(current)
                }
            } else if current.nodeType == "parameter" || current.nodeType == "variadic_parameter" {
                count += 1
            }
            parameter = current.nextNamedSibling
        }
        let result = node.child(byFieldName: "return_type").map(written)
        let ownParameters = typeParameters(of: node)
        var genericNames = ownParameters
        var implementation: RustModules.ImplHeader?
        if let container = node.parent?.parent, ["impl_item", "trait_item"].contains(container.nodeType ?? "") {
            let parameters = typeParameters(of: container)
            genericNames.formUnion(parameters)
            if container.nodeType == "impl_item", let owner = container.child(byFieldName: "type") {
                implementation = .init(
                    offset: container.range.location,
                    owner: written(owner),
                    typeParameters: parameters,
                    bounds: RustModules.genericBounds(of: container, written: written)
                )
            }
        }
        let methodBounds = RustModules.genericBounds(of: node, written: written)
        return RustModules.CallableSignature(
            parameterCount: count,
            takesReceiver: receiver,
            result: result,
            typeParameters: genericNames,
            receiverIndirections: receiverIndirections,
            explicitReceiver: explicitReceiver,
            implementation: implementation,
            methodBounds: methodBounds,
            dispatchBounds: methodBounds.filter { bound in
                // The call supplies a subject rooted in a method parameter; dispatch drops other bounds naming one.
                guard !bound.subject.hasPrefix("::"), let root = RustModules.pathSegments(bound.subject).first
                else { return true }
                return !ownParameters.contains(root)
            },
            methodParameters: ownParameters
        )
    }

    private func shorthandReceiver(_ node: Node) -> [String] {
        var child = node.firstChild
        var borrowed = false
        var mutable = false
        while let token = child {
            borrowed = borrowed || token.nodeType == "&"
            mutable = mutable || token.nodeType == "mutable_specifier" || token.nodeType == "mut"
            child = token.nextSibling
        }
        return borrowed ? [mutable ? "&mut" : "&"] : []
    }

    private func typeParameters(of node: Node) -> Set<String> {
        var child = node.child(byFieldName: "type_parameters")?.namedChild(at: 0)
        var result: Set<String> = []
        while let parameter = child {
            if parameter.nodeType == "type_parameter", let name = parameter.child(byFieldName: "name") {
                result.insert(RustModules.identifier(written(name)))
            }
            child = parameter.nextNamedSibling
        }
        return result
    }

    private func written(_ node: Node) -> String {
        text.substring(with: node.range)
    }

    private func readUse(
        _ root: Node, at location: Location, remaining: inout Int, into facts: inout RustModules.FileFacts
    ) -> Bool {
        var pending = [(node: root, prefix: UsePath(), siblings: false)]
        while let (node, prefix, siblings) = pending.popLast() {
            guard remaining > 0 else { return false }
            remaining -= 1
            if siblings, let next = node.nextNamedSibling {
                pending.append((next, prefix, true))
            }
            switch node.nodeType {
            case "scoped_use_list":
                guard let list = node.child(byFieldName: "list") else { continue }
                let path = path(of: node.child(byFieldName: "path"), remaining: &remaining)
                let absolutePrefix = path ?? UsePath(absolute: node.firstChild?.nodeType == "::")
                pending.append((list, prefix.appending(absolutePrefix), false))
            case "use_list":
                if let first = node.namedChild(at: 0) {
                    pending.append((first, prefix, true))
                }
            case "use_wildcard":
                let path = path(of: node.namedChild(at: 0), remaining: &remaining) ?? UsePath()
                let full = prefix.appending(path)
                facts.globs.append(RustModules.Glob(
                    path: full.segments, module: location.module, scope: location.scope, absolute: full.absolute
                ))
            case "use_as_clause":
                guard let path = path(of: node.child(byFieldName: "path"), remaining: &remaining),
                      let aliasNode = node.child(byFieldName: "alias"),
                      let alias = spelling(aliasNode) ?? (written(aliasNode) == "_" ? "_" : nil)
                else { continue }
                addImport(prefix.appending(path), as: alias, allowsAnonymous: true, at: location, into: &facts)
            default:
                guard let path = path(of: node, remaining: &remaining) else { continue }
                addImport(prefix.appending(path), at: location, into: &facts)
            }
        }
        return true
    }

    private func addImport(
        _ path: UsePath,
        as alias: String? = nil,
        allowsAnonymous: Bool = false,
        at location: Location,
        into facts: inout RustModules.FileFacts
    ) {
        var segments = path.segments
        if segments.last == "self", segments.count > 1 {
            segments.removeLast()
        }
        guard let local = alias ?? segments.last, local != "self" else { return }
        let binding = RustModules.Import(
            path: segments, local: local, module: location.module, scope: location.scope, absolute: path.absolute
        )
        if local != "_" {
            facts.imports.append(binding)
        } else if allowsAnonymous {
            facts.anonymousImports.append(binding)
        }
    }

    private func path(of root: Node?, remaining: inout Int) -> UsePath? {
        var reversed: [String] = []
        var current = root
        while let node = current {
            guard remaining > 0 else { return nil }
            remaining -= 1
            if node.nodeType == "scoped_identifier" {
                guard let name = spelling(node.child(byFieldName: "name")) else { return nil }
                reversed.append(name)
                current = node.child(byFieldName: "path")
                if current == nil {
                    return UsePath(segments: reversed.reversed(), absolute: node.firstChild?.nodeType == "::")
                }
            } else {
                guard let name = spelling(node) else { return nil }
                reversed.append(name)
                return UsePath(segments: reversed.reversed())
            }
        }
        return nil
    }

    private func spelling(_ node: Node?) -> String? {
        guard let node, !node.isMissing, let kind = node.nodeType,
              ["identifier", "crate", "self", "super"].contains(kind)
        else { return nil }
        return RustModules.identifier(text.substring(with: node.range))
    }
}
