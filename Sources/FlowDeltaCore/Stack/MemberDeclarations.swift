/// One member's declarations in an entity.
struct MemberDeclaration: Equatable {
    /// The tokens of each declaration without its value, computed body or raw value, so changing those alone keeps
    /// them.
    var signatures: Set<String> = []
    /// Every token of the declarations, in source order.
    var tokens: [String] = []
    /// Whether a declaration is a Swift enum case or `static` or `class` property, which an implicit member
    /// expression such as `.empty` can name (`MemberSyntax.declaresTypeMembers(_:language:)`).
    var isTypeLevel = false
    var receiverTypes: Set<MemberPropertyType> = []
}

struct MemberPropertyType: Hashable, Sendable {
    let name: String?
    let pythonImport: PythonReceiverImport?
    let scriptClass: ScriptLocalClassID?
    let isStatic: Bool
    let isExplicit: Bool
    var pythonInstanceAnnotation = false
    var pythonAnnotationOnly = false

    var hasReceiver: Bool {
        name != nil || pythonImport != nil || scriptClass != nil
    }
}

/// The members an entity declares, and how a change to it changes them, for `MemberReferences`.
enum MemberDeclarations {
    /// The type an entity is, by its last name component, or nil when it is not a type.
    static func ownType(of entity: SourceEntity) -> String? {
        guard entity.kind == .type || entity.kind == .typeExtension else { return nil }
        return entity.name.split(separator: ".").last.map(String.init) ?? entity.name
    }

    /// The type the entity is or is declared in, by its last name component, such as `Inner` for a method in an
    /// `extension Outer.Inner`, or nil when it is neither. A Rust `impl` for a reference or a pointer, such as
    /// `impl Add for &'a Vector`, extends the type it points to, `Vector`.
    static func container(of entity: SourceEntity, language: SourceLanguage) -> String? {
        if let own = ownType(of: entity) {
            return own
        }
        guard let owner = entity.resolvedContainerPath.last else { return nil }
        if language == .rust {
            return RustModules.receiverPointee(owner)
        }
        return owner.split(separator: ".").last.map(String.init)
    }

    /// The member a method entity is: its name, or nil when it is not a method.
    static func methodName(of entity: SourceEntity) -> String? {
        let name = MemberReferences.identifier(entity.name)
        return entity.kind == .method && MemberReferences.isIdentifier(name) ? name : nil
    }

    static func isStatic(_ entity: SourceEntity) -> Bool {
        entity.scriptIsStatic
            ?? entity.declarationHeader?.prefix { $0 != "(" }.contains { $0 == "static" || $0 == "class" }
            ?? false
    }

    /// Whether the entity is a function declared inside another callable of its file. A file is its path's bytes,
    /// so a callable whose offsets span the entity's in a file whose path differs only in how an accent is composed
    /// does not contain it.
    static func isLocal(_ entity: SourceEntity, in entities: [SourceEntity]) -> Bool {
        entity.kind == .method && entities.contains { other in
            other.id != entity.id && ExactPath.isSame(other.path, as: entity.path) && isCallable(other.kind)
                && other.range.start <= entity.range.start && entity.range.end <= other.range.end
        }
    }

    /// Whether two sides of a method declare it alike: the same modifiers, parameters and results.
    static func hasSameSignature(_ old: SourceEntity, as new: SourceEntity) -> Bool {
        old.declarationHeader == new.declarationHeader
    }

    /// The members that a type's own body or a method's assignments declare, by member name.
    static func declarations(
        in entity: SourceEntity,
        language: SourceLanguage,
        entities: [SourceEntity],
        pythonCaptured: PythonCapturedBindings = PythonCapturedBindings(),
        pythonNamespace: PythonReceiverNamespace = PythonReceiverNamespace()
    ) -> [String: MemberDeclaration] {
        let isType = ownType(of: entity) != nil
        // Only a Python or script method's assignments declare members, so a Swift or Go method's body goes unread.
        guard isType || entity.kind == .method && MemberSyntax.declaresAssignedMembers(language) else { return [:] }
        let nested = isType ? nestedRanges(in: entity, entities: entities) : []
        var pythonFlow: PythonReceiverFlow?
        var scriptFlow: ScriptReceiverFlow?
        func prepareScriptFlow() {
            if scriptFlow == nil {
                scriptFlow = MemberReceiverBindings.scriptFlow(of: entity, language: language, in: entities)
            }
        }
        let constructor: ((SyntaxNode) -> ReceiverTypeHint)? = if language == .python {
            { value in
                guard value.kind == "call", let function = value.firstChild(fieldName: "function"),
                      let type = MemberReceiverBindings.typeName(leaves(of: function).map(\.text))
                else { return ReceiverTypeHint() }
                if pythonFlow == nil {
                    pythonFlow = MemberReceiverBindings.pythonFlow(
                        of: entity, captured: pythonCaptured.states, namespace: pythonNamespace
                    )
                }
                return pythonFlow?.constructor(type, at: function.range.start.utf16Offset) ?? ReceiverTypeHint()
            }
        } else if MemberFamily(language) == .script {
            { value in
                guard value.kind == "new_expression" else { return ReceiverTypeHint() }
                prepareScriptFlow()
                return scriptFlow?.literal(value) ?? ReceiverTypeHint()
            }
        } else {
            nil
        }
        let scriptAnnotation: ((SyntaxNode) -> ReceiverTypeHint)? = MemberFamily(language) == .script ? { annotation in
            prepareScriptFlow()
            return scriptFlow?.annotatedHint(annotation) ?? ReceiverTypeHint()
        } : nil
        var result: [String: MemberDeclaration] = [:]
        func visit(_ node: SyntaxNode, infer: Bool) {
            if isInside(node, nested) || language == .python && !isType && pythonNestedScope(node) {
                return
            }
            let names = isType
                ? MemberSyntax.typeMembers(declaredBy: node, language: language)
                : MemberSyntax.assignedMembers(declaredBy: node, language: language)
            guard names.isEmpty else {
                let tokens = leaves(of: node).map(\.text)
                let isTypeLevel = isType && MemberSyntax.declaresTypeMembers(node, language: language)
                let property = MemberSyntax.propertyType(
                    declaredBy: node,
                    language: language,
                    infer: infer,
                    inType: isType,
                    inStaticMethod: entity.kind == .method && MemberFamily(language) == .script && isStatic(entity),
                    constructor: constructor,
                    scriptAnnotation: scriptAnnotation
                )
                for spelledName in names {
                    let name = MemberReferences.identifier(spelledName)
                    guard MemberReferences.isIdentifier(name) else { continue }
                    let signature = MemberSyntax.signature(of: spelledName, declaredBy: node, language: language)
                    result[name, default: MemberDeclaration()].signatures.insert(signature.joined(separator: " "))
                    result[name, default: MemberDeclaration()].tokens += tokens
                    if isTypeLevel {
                        result[name, default: MemberDeclaration()].isTypeLevel = true
                    }
                    if let property {
                        result[name, default: MemberDeclaration()].receiverTypes.insert(property)
                    }
                }
                return
            }
            let unconditional = infer && !node.kind.hasPrefix("if_") && !node.kind.hasPrefix("for_")
                && !node.kind.hasPrefix("while_") && !node.kind.hasPrefix("function_")
                && !node.kind.contains("lambda") && node.kind != "arrow_function"
            for child in node.children {
                visit(child, infer: unconditional)
            }
        }
        visit(entity.body, infer: true)
        return result
    }

    private static func pythonNestedScope(_ node: SyntaxNode) -> Bool {
        ["function_definition", "class_definition", "lambda", "decorated_definition"].contains(node.kind)
    }

    /// How each member's declarations differ between the sides.
    static func changes(
        from old: [String: MemberDeclaration],
        to new: [String: MemberDeclaration]
    ) -> [String: MemberDefinition.Change] {
        var result: [String: MemberDefinition.Change] = [:]
        for (name, declaration) in new {
            if let former = old[name] {
                if former.signatures != declaration.signatures {
                    result[name] = .changed
                } else if former.tokens != declaration.tokens {
                    result[name] = .body
                }
            } else {
                result[name] = .added
            }
        }
        for name in old.keys where new[name] == nil {
            result[name] = .removed
        }
        return result
    }

    /// The type a callable declares as its result, when that is a single type name: Swift's and Python's `-> Name`,
    /// TypeScript's `): Name` and Go's `) Name` or `) *Name`. Nil for any other result.
    static func resultType(of entity: SourceEntity, language: SourceLanguage) -> String? {
        guard isCallable(entity.kind), var header = entity.declarationHeader else { return nil }
        if language == .rust, let bounds = header.firstIndex(of: "where") {
            header.removeSubrange(bounds...)
        }
        while let last = header.last, ["?", "!", ":", "{"].contains(last) {
            header.removeLast()
        }
        guard let type = header.last, MemberReferences.isIdentifier(type), header.count >= 2 else { return nil }
        var start = header.count - 1
        while start >= 2, header[start - 1] == ".", MemberReferences.isIdentifier(header[start - 2]) {
            start -= 2
        }
        guard start > 0 else { return nil }
        let before = header[start - 1]
        let isResult = switch language {
        case .swift, .python: before == "->"
        case .typescript: before == ":" && start >= 2 && header[start - 2] == ")"
        case .go: before == ")" || before == "*" && start >= 2 && header[start - 2] == ")"
        // `-> Cart`, `-> &Cart` and `-> &mut Cart`; `Self` stays, for the reader to give its owner.
        case .rust: before == "->" || ["&", "mut"].contains(before) && header[..<start].contains("->")
        case .javascript: false
        }
        return isResult ? header[start...].joined() : nil
    }

    /// The ranges of the entities declared inside a type in its file, byte for byte, which are not part of the type's
    /// own body.
    static func nestedRanges(in type: SourceEntity, entities: [SourceEntity]) -> [SourceRange] {
        entities.filter {
            $0.id != type.id && ExactPath.isSame($0.path, as: type.path) && type.range.start <= $0.range.start
                && $0.range.end <= type.range.end
        }.map(\.range)
    }

    static func isInside(_ node: SyntaxNode, _ ranges: [SourceRange]) -> Bool {
        ranges.contains { $0.start <= node.range.start && node.range.end <= $0.end }
    }

    /// The node's leaves in source order, without comments and without the subtrees inside `excluded`.
    static func leaves(of node: SyntaxNode, outside excluded: [SourceRange] = []) -> [SyntaxNode] {
        var result: [SyntaxNode] = []
        func visit(_ node: SyntaxNode) {
            if isInside(node, excluded) {
                return
            }
            if node.children.isEmpty {
                if !node.kind.hasSuffix("comment") {
                    result.append(node)
                }
            } else {
                node.children.forEach(visit)
            }
        }
        visit(node)
        return result
    }

    static func isCallable(_ kind: EntityKind) -> Bool {
        switch kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration: true
        case .type, .typeExtension, .topLevelBinding: false
        }
    }
}
