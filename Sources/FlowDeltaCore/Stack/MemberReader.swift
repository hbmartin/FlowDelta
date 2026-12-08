/// The members one side of an entity reads, for `MemberReferences` and call resolution.
package struct MemberReads: Sendable {
    /// Each member read, with one receiver per read: the names after `.` or `?.` in source order, then in a Swift
    /// callable in a type the members it reads through implicit `self`, as reads through its owner, and in
    /// TypeScript and JavaScript the members its destructurings name, through the destructured value. In Python,
    /// JavaScript and for TypeScript's own inferred fields, a plain assignment can declare its member.
    package let receivers: [String: [MemberReceiver]]
    /// The receiver of each name after `.` or `?.`, by the UTF-16 offset in the file where the name's token starts,
    /// such as `foo`'s in `x.foo()`. Unlike `receivers`, it includes the targets of plain assignments. A name that is
    /// not an identifier token, such as Swift's `.init`, has none.
    package let receiverAt: [Int: MemberReceiver]
    /// The type the entity is or is in.
    package let selfType: String?
    /// The identifiers in the entity's tokens and declaration header.
    package let names: Set<String>
    /// The members read through a Swift key path such as `\.depth`, which, unlike an implicit member expression such
    /// as `.empty`, names an instance member.
    package let keyPathMembers: Set<String>
    package let bindings: MemberReceiverBindings
}

/// Reads the members that one side of a file's entities read, and what each read's receiver says about its type.
package struct MemberReader: Sendable {
    private let entities: [SourceEntity]
    var typeNames: MemberTypeNames
    private let scriptClasses: [StableID: ScriptLocalClassID]
    private let scriptFileNames: Set<String>
    private let simpleScriptConstructors: [String: Int]
    private let pythonCaptures: PythonCaptureIndex?
    private let pythonNamespace: PythonReceiverNamespace
    var importedScriptValues: [String: MemberScope] = [:]
    var importedScriptTypes: [String: Set<MemberScope>] = [:]
    let scriptTypeImports: [MemberModuleImport]
    /// The modules and packages the file imports, by the names its code uses for them.
    package let imports: Set<String>
    /// The import statements of a TypeScript, JavaScript or Python file, in source order.
    let moduleImports: [MemberModuleImport]
    private let importNamespaces: Set<String>
    /// The names that the file qualifies with each namespace its imports give a module, such as `Props` in
    /// `Util.Props`.
    let qualifiedNames: [String: Set<String>]
    let scriptReexports: [MemberModuleImport]
    let scriptLocalExports: [String: String]
    let scriptExplicitLocalExportNames: Set<String>
    private let legacyLocalExports: Set<String>
    /// Git export metadata for a module whose declarations were not analyzed.
    let hasSupplementalScriptExports: Bool
    package let scriptFacts: ScriptModuleFacts?
    let isAmbientScript: Bool
    let scriptGlobalTypes: Set<[String]>

    /// A reader of the entities of one side of a file, whose snapshot gives its imports.
    package init(
        entities: [SourceEntity],
        snapshot: SourceSnapshot?,
        typeNames: MemberTypeNames,
        supplementalReexports: [MemberModuleImport] = [],
        supplementalExplicitExports: [String] = [],
        supplementalLocalExports: [String: String]? = nil,
        scriptClasses: [StableID: ScriptLocalClassID] = [:],
        pythonCaptures: PythonCaptureIndex? = nil,
        pythonNamespace: PythonReceiverNamespace = PythonReceiverNamespace()
    ) {
        self.entities = entities
        self.typeNames = typeNames
        self.scriptClasses = scriptClasses
        self.pythonCaptures = pythonCaptures
        self.pythonNamespace = pythonNamespace
        let facts = snapshot?.scriptFacts
        scriptFacts = facts
        hasSupplementalScriptExports = snapshot == nil && entities.isEmpty && supplementalLocalExports != nil
        scriptFileNames = Set(entities.filter { entity in
            entity.kind == .topLevelBinding || entity.kind == .function || entity.kind == .type
        }.map(\.name)).union(facts?.importBindings.keys.map(\.self) ?? [])
        let classes = entities.filter {
            $0.kind == .type && $0.resolvedContainerPath.isEmpty && scriptClasses[$0.id] == nil
        }
        simpleScriptConstructors = Dictionary(grouping: classes, by: \.name).compactMapValues { declarations in
            guard let entity = declarations.first, declarations.count == 1,
                  let header = entity.declarationHeader, header.contains("class"),
                  !header.contains("extends"), !header.contains("@"),
                  entity.body.children.filter(\.isNamed).allSatisfy({ member in
                      member.kind.hasSuffix("comment") || member.kind == "method_definition"
                          && member.firstChild(fieldName: "name")?.text != "constructor"
                  })
            else { return nil }
            return entity.range.end.utf16Offset
        }
        let statements = facts?.activeImports ?? snapshot.map {
            MemberImports.moduleImports(in: $0.text, language: $0.language)
        } ?? []
        imports = if facts != nil {
            Set(statements.flatMap { Array($0.names.keys) + Array($0.namespaces) })
        } else {
            snapshot.map { MemberImports.names(in: $0.text, language: $0.language) } ?? []
        }
        let namespaces = Set(statements.flatMap(\.namespaces))
        importNamespaces = namespaces
        moduleImports = statements
        scriptTypeImports = facts?.typeLookupImports ?? statements
        qualifiedNames = namespaces.isEmpty
            ? [:]
            : snapshot.map { MemberImports.qualifiedNames(in: $0.text, by: namespaces) } ?? [:]
        if let snapshot, let facts {
            let surface = facts.exportSurface
            scriptReexports = surface.reexports
            scriptLocalExports = surface.localExports
            scriptExplicitLocalExportNames = surface.localNames
            legacyLocalExports = []
            isAmbientScript = MemberImports.isScriptDeclarationFile(snapshot.path)
                && facts.scope == .ambient
            scriptGlobalTypes = Set(entities.filter { entity in
                entity.kind == .type && facts.globalRanges.contains { $0.contains(entity.range.start.utf16Offset) }
            }.map(MemberIndex.typePath))
        } else {
            scriptReexports = supplementalReexports
            scriptLocalExports = supplementalLocalExports ?? [:]
            scriptExplicitLocalExportNames = Set(supplementalExplicitExports)
            legacyLocalExports = supplementalLocalExports == nil
                ? Set(entities.filter { $0.kind == .type }.map(\.name)) : []
            isAmbientScript = false
            scriptGlobalTypes = []
        }
    }

    func pythonCapturedBindings(of entity: SourceEntity) -> PythonCapturedBindings {
        pythonCaptures?.bindings(for: entity) ?? PythonCapturedBindings()
    }

    /// The local declaration and module routes for the requested script export.
    func scriptExport(
        named name: String, followedBy tail: [String]
    ) -> (local: String?, reexports: [(module: String, names: [String])]) {
        let explicit = scriptReexports.filter { $0.names[name] != nil || $0.namespaces.contains(name) }
        if !explicit.isEmpty || scriptExplicitLocalExportNames.contains(name) {
            let sources = explicit.compactMap { statement -> (String, [String])? in
                if let original = statement.names[name] {
                    return (statement.module, [original] + tail)
                }
                return tail.isEmpty ? nil : (statement.module, tail)
            }
            let legacy = name != "default" && explicit.isEmpty && legacyLocalExports.contains(name) ? name : nil
            return (scriptLocalExports[name] ?? legacy, sources)
        }
        guard name != "default" else { return (scriptLocalExports[name], []) }
        return (name, scriptReexports.filter(\.importsAll).map { ($0.module, [name] + tail) })
    }

    /// The original name imported as `local`, such as `Props` in `{ Props as P }`.
    /// Returns `local` when no named import supplies another name.
    func importedName(of local: String) -> String {
        moduleImports.lazy.compactMap { $0.names[local] }.first { $0 != "default" } ?? local
    }

    package static func isStatic(_ entity: SourceEntity) -> Bool {
        MemberDeclarations.isStatic(entity)
    }

    package static func declaredResultType(of entity: SourceEntity, language: SourceLanguage) -> String? {
        MemberDeclarations.resultType(of: entity, language: language)
    }

    func reads(
        of entity: SourceEntity,
        language: SourceLanguage,
        ownerPath: [String]? = nil,
        resolveProperty: (MemberReceiver, String, Bool) -> MemberReceiver? = { _, _, _ in nil }
    ) -> MemberReads {
        let nested = nestedRanges(of: entity)
        let tokens = MemberDeclarations.leaves(of: entity.body, outside: nested)
        // A Python or script assignment such as `self.x = 1` can declare its member; a Swift or Go one needs the
        // declaration, so it uses the member.
        let writes = switch MemberFamily(language) {
        case .python, .script: MemberSyntax.writtenMembers(in: entity.body, language: language, outside: nested)
        case .swift, .go: Set<Int>()
        }
        let context = readingContext(of: entity, language: language, ownerPath: ownerPath)
        var receivers: [String: [MemberReceiver]] = [:]
        var receiverAt: [Int: MemberReceiver] = [:]
        var keyPathMembers: Set<String> = []
        for index in tokens.indices.dropFirst() {
            let token = tokens[index]
            let dot = tokens[index - 1]
            let member = MemberReferences.identifier(token.text)
            guard token.isNamed, dot.text == "." || dot.text == "?.", MemberReferences.isIdentifier(member)
            else { continue }
            let classified = readReceiver(
                ofDotAt: index - 1, in: tokens, context: context, earlier: receiverAt, resolveProperty: resolveProperty
            )
            receiverAt[token.range.start.utf16Offset] = classified
            if classified == .implicit, index >= 2, tokens[index - 2].text == "\\" {
                keyPathMembers.insert(member)
            }
            if !writes.contains(token.range.start.utf16Offset)
                || language == .typescript && classified != context.selfReceiver(at: token.range.start.utf16Offset)
            {
                receivers[member, default: []].append(classified)
            }
        }
        switch context.family {
        case .swift:
            // A bare `width` in a method reads the same member as `self.width`, so rewriting one as the other changes
            // no read.
            if let selfType = context.selfType {
                for member in MemberImplicitReads.reads(of: entity) {
                    receivers[member, default: []].append(context.selfReceiver() ?? .type(selfType))
                }
            }
        case .script:
            let destructured = destructuredReads(of: entity, language: language, in: (tokens, nested), context: context)
            for read in destructured {
                receivers[read.member, default: []].append(read.receiver)
            }
        case .python, .go:
            break
        }
        let names = tokens.map(\.text).filter(MemberReferences.isIdentifier) + (entity.declarationHeader ?? [])
        return MemberReads(
            receivers: receivers,
            receiverAt: receiverAt,
            selfType: context.selfType,
            names: Set(names),
            keyPathMembers: keyPathMembers,
            bindings: context.bindings
        )
    }

    private func readReceiver(
        ofDotAt dot: Int,
        in tokens: [SyntaxNode],
        context: Context,
        earlier: [Int: MemberReceiver],
        resolveProperty: (MemberReceiver, String, Bool) -> MemberReceiver?
    ) -> MemberReceiver {
        let direct = receiver(ofDotAt: dot, in: tokens, context: context)
        guard direct == .opaque, dot >= 3 else { return direct }
        let fieldIndex = ["?", "!"].contains(tokens[dot - 1].text) ? dot - 2 : dot - 1
        guard fieldIndex >= 2, [".", "?."].contains(tokens[fieldIndex - 1].text),
              let owner = earlier[tokens[fieldIndex].range.start.utf16Offset]
        else { return direct }
        let expression = fieldIndex - 2
        let spelling = MemberReferences.identifier(tokens[expression].text)
        let staticAccess = switch owner {
        case let .scriptType(_, isStatic), let .scriptLocalClass(_, isStatic), let .scriptImportedType(_, isStatic):
            isStatic
        case .type where context.family != .go, .owner where context.family != .go:
            if context.selfNames.contains(spelling) {
                spelling == "Self" || spelling == "cls" || context.isStatic
            } else {
                spelling.first?.isUppercase == true
                    && !context.bindings.contains(spelling, at: tokens[expression].range.start.utf16Offset)
            }
        default:
            false
        }
        return resolveProperty(owner, MemberReferences.identifier(tokens[fieldIndex].text), staticAccess) ?? direct
    }

    /// An entity's body tokens in source order, excluding comments and declarations nested in a type.
    package func tokens(of entity: SourceEntity) -> [SyntaxNode] {
        MemberDeclarations.leaves(of: entity.body, outside: nestedRanges(of: entity))
    }

    /// What a receiver means inside one entity.
    package struct Context: Sendable {
        /// The entity's language family.
        package let family: MemberFamily
        /// The type the entity is or is in.
        package let selfType: String?
        /// The names that mean `selfType`: `self`, `this`, `Self`, `cls`, and a Go method's receiver.
        package let selfNames: Set<String>
        let ownerPath: [String]
        let bindings: MemberReceiverBindings
        let pythonNamespace: PythonReceiverNamespace
        let path: String
        let isStatic: Bool
        let scriptClass: ScriptLocalClassID?
        let staticFields: [Range<Int>]

        func selfReceiver(at offset: Int? = nil) -> MemberReceiver? {
            let staticInitializer = offset.map { position in staticFields.contains { $0.contains(position) } }
            let typeLevel = isStatic || staticInitializer == true
            if let scriptClass {
                return .scriptLocalClass(scriptClass, isStatic: typeLevel)
            }
            guard let selfType else { return nil }
            return switch family {
            case .swift: .owner(ownerPath)
            case .script: .scriptType(selfType, isStatic: typeLevel)
            case .python, .go: .type(selfType)
            }
        }
    }

    func pythonNamespace(for entity: SourceEntity) -> PythonReceiverNamespace {
        pythonNamespace.inExecutionOrder(entity.kind == .type && pythonCaptures?.enclosed.contains(entity.id) != true)
    }

    /// The context in which `receiver(at:in:context:)` classifies the entity's receivers.
    package func readingContext(
        of entity: SourceEntity, language: SourceLanguage, ownerPath: [String]? = nil
    ) -> Context {
        let namespace = pythonNamespace(for: entity)
        return Context(
            family: MemberFamily(language),
            selfType: MemberDeclarations.container(of: entity),
            selfNames: selfNames(of: entity, language: language),
            ownerPath: ownerPath ?? MemberIndex.indexedTypePath(of: entity, facts: scriptFacts),
            bindings: MemberReceiverBindings(
                entity: entity,
                language: language,
                typeNames: typeNames,
                goImports: language == .go ? imports : [],
                entities: entities,
                scriptFileNames: scriptFileNames,
                simpleScriptConstructors: simpleScriptConstructors,
                pythonCaptured: pythonCaptures?.bindings(for: entity) ?? PythonCapturedBindings(),
                pythonNamespace: namespace
            ),
            pythonNamespace: namespace,
            path: entity.path,
            isStatic: MemberFamily(language) == .script ? entity.kind == .method && MemberDeclarations.isStatic(entity)
                : entity.declarationHeader?.prefix { $0 != "(" }.contains {
                    $0 == "static" || $0 == "class" || $0 == "classmethod"
                } == true,
            scriptClass: scriptClasses[entity.id],
            staticFields: MemberFamily(language) == .script && entity.kind == .type
                ? entity.body.children.filter(MemberSyntax.isStaticField).map(\.range.utf16Range) : []
        )
    }

    /// The members that the entity's destructurings read, in source order, each with the receiver of the expression
    /// it destructures: `.variable("frame")` for `const {width} = frame`.
    private func destructuredReads(
        of entity: SourceEntity,
        language: SourceLanguage,
        in body: (tokens: [SyntaxNode], nested: [SourceRange]),
        context: Context
    ) -> [(member: String, receiver: MemberReceiver)] {
        let tokens = body.tokens
        let destructurings = MemberSyntax.destructuredMembers(in: entity.body, language: language, outside: body.nested)
        guard !destructurings.isEmpty else { return [] }
        var tokenAt: [Int: Int] = [:]
        for index in tokens.indices where tokenAt[tokens[index].range.start.utf16Offset] == nil {
            tokenAt[tokens[index].range.start.utf16Offset] = index
        }
        return destructurings.flatMap { destructuring in
            // The expression's last token ends it, as the token before a dot ends a receiver.
            let expression = Self.receiverExpression(in: destructuring.value)
            var last = expression
            while let child = last?.children.last(where: { !$0.kind.hasSuffix("comment") }) {
                last = child
            }
            let classified = last.flatMap { tokenAt[$0.range.start.utf16Offset] }
                .map { receiver(at: $0, in: tokens, context: context) } ?? .opaque
            let value = destructuredReceiver(classified, expression: expression, context: context)
            return destructuring.members.filter(MemberReferences.isIdentifier).map { ($0, value) }
        }
    }

    private func destructuredReceiver(
        _ receiver: MemberReceiver, expression: SyntaxNode?, context: Context
    ) -> MemberReceiver {
        guard let expression, expression.kind == "as_expression",
              let annotation = expression.children.last(where: \.isNamed), annotation.kind != "type_query"
        else { return receiver }
        let hint = ReceiverTypeHint.read(MemberDeclarations.leaves(of: annotation).map(\.text), language: .typescript)
        if let type = hint.type, let root = type.split(separator: ".").first.map(String.init) {
            if root == type {
                let offset = annotation.range.start.utf16Offset
                let parameter = scriptFacts?.typeParameterScope(root, at: offset)
                let binding = context.bindings.binding(named: root, at: offset)
                if let binding, let local = binding.scriptClassDeclaration,
                   parameter == nil || binding.scriptScope.map({ scope in
                       parameter?.contains(scope.lowerBound) == true
                           && scope.upperBound <= (parameter?.upperBound ?? scope.upperBound)
                   }) == true
                {
                    return .scriptLocalClass(local, isStatic: false)
                }
                if parameter != nil {
                    return .opaque
                }
            }
            if scriptTypeImports.contains(where: { $0.names[root] != nil || $0.namespaces.contains(root) }) {
                return .scriptType(type, isStatic: false)
            }
        }
        return switch receiver {
        case let .scriptType(type, _): .scriptType(type, isStatic: false)
        case let .scriptImportedType(scope, _): .scriptImportedType(scope, isStatic: false)
        case let .scriptLocalClass(type, _): .scriptLocalClass(type, isStatic: false)
        default: receiver
        }
    }

    /// The expression that a destructured value reads its members from: the value when it is a name, a member
    /// access, a call, `new`, `this` or an `as` or `satisfies` cast, or the operand of `await`, of a non-null `!` or
    /// of parentheses. Nil for any other value, such as `a ?? b` or `c ? a : b`, whose last token need not be its
    /// type's.
    private static func receiverExpression(in value: SyntaxNode) -> SyntaxNode? {
        switch value.kind {
        case "identifier", "member_expression", "call_expression", "new_expression", "this", "as_expression":
            value
        case "parenthesized_expression", "await_expression", "non_null_expression", "satisfies_expression":
            value.children.first { $0.isNamed && !$0.kind.hasSuffix("comment") }.flatMap(receiverExpression(in:))
        default:
            nil
        }
    }

    /// The ranges of the entities declared inside a type, which its reads leave out; none for any other entity.
    private func nestedRanges(of entity: SourceEntity) -> [SourceRange] {
        MemberDeclarations.ownType(of: entity) == nil
            ? []
            : MemberDeclarations.nestedRanges(in: entity, entities: entities)
    }

    /// The names that mean the entity's own type: `self`, `this`, `Self`, `cls`, and a Go method's receiver.
    private func selfNames(of entity: SourceEntity, language: SourceLanguage) -> Set<String> {
        var names: Set = ["self", "this", "Self", "cls"]
        // `func (p *Panel) Area()` lists its receiver first, after `func (`; an unnamed receiver lists none.
        if language == .go, entity.kind == .method, let receiver = entity.parameterNames?.first,
           entity.declarationHeader?.dropFirst(2).first == receiver
        {
            names.insert(receiver)
        }
        return names
    }

    /// The receiver of the member read after the dot at `dot`: a Swift implicit member or key path, or else the
    /// expression that ends before the dot and any `?` or `!` after it.
    private func receiver(ofDotAt dot: Int, in tokens: [SyntaxNode], context: Context) -> MemberReceiver {
        var position = dot - 1
        if position >= 0, tokens[position].text == "?" || tokens[position].text == "!" {
            position -= 1
        }
        // Swift parses an implicit member's dot as a prefix operator, and a key path's `\.name` has no type.
        if context.family == .swift,
           tokens[dot].fieldName == "operation" || position < 0 || tokens[position].text == "\\"
        {
            return .implicit
        }
        return receiver(at: position, in: tokens, context: context)
    }

    /// What the expression that ends at the token at `tokenIndex` says about its type, as a receiver: `self` and its
    /// kin, a type name or alias, a constructor call or a call with a declared result, a variable, or nothing
    /// (`.opaque`) for a subscript result, a literal, `super`, an import, a well-known global, or an index outside
    /// `tokens`. In Swift a keyword such as `case` or `return` ends no expression, so a dot after it starts an
    /// implicit member, and the keyword gives `.implicit`.
    package func receiver(at tokenIndex: Int, in tokens: [SyntaxNode], context: Context) -> MemberReceiver {
        guard tokens.indices.contains(tokenIndex) else { return .opaque }
        let token = tokens[tokenIndex]
        let text = MemberReferences.identifier(token.text)
        if text == ")" {
            return callResult(endingAt: tokenIndex, in: tokens, context: context)
        }
        // A subscript result, a literal or `super` names no type.
        guard text != "super", MemberReferences.isIdentifier(text) else { return .opaque }
        if !token.isNamed, context.selfNames.contains(text) {
            return context.selfReceiver(at: token.range.start.utf16Offset) ?? .opaque
        }
        // After a keyword, such as Swift's `case .swift:`, the dot starts an implicit member.
        guard tokens[tokenIndex].isNamed else { return context.family == .swift ? .implicit : .opaque }
        if tokenIndex > 0, [".", "?."].contains(tokens[tokenIndex - 1].text) {
            if context.family == .python, let first = Self.dottedRoot(endingAt: tokenIndex, in: tokens) {
                let root = tokens[first]
                let offset = root.range.start.utf16Offset
                let local = context.bindings.binding(named: root.text, at: offset)
                if let binding = local ?? context.pythonNamespace.binding(root.text, at: offset),
                   local == nil || binding.pythonImport != nil
                {
                    return pythonBoundReceiver(tokens[first ... tokenIndex].map(\.text).joined(), binding: binding)
                }
            }
            return qualifiedType(endingAt: tokenIndex, in: tokens, context: context).map {
                context.family == .script ? .scriptType($0, isStatic: true) : .type($0)
            } ?? .opaque
        }
        return namedReceiver(text, at: token.range.start.utf16Offset, context: context)
    }

    private func namedReceiver(_ text: String, at offset: Int, context: Context) -> MemberReceiver {
        if let binding = context.bindings.binding(named: text, at: offset)
            ?? context.pythonNamespace.nonImportBinding(text, at: offset)
        {
            if context.family == .python, binding.evidence == .variable, context.selfNames.contains(text) {
                return context.selfReceiver(at: offset) ?? .opaque
            }
            if context.family == .python, binding.pythonImport != nil || binding.pythonModuleClass != nil {
                return pythonBoundReceiver(text, binding: binding)
            }
            if let type = binding.pythonClassObject {
                return .type(type)
            }
            return binding.receiver(named: text, family: context.family)
        }
        if context.selfNames.contains(text) {
            return context.selfReceiver(at: offset) ?? .opaque
        }
        if context.family == .go, let type = typeNames.goType(of: text, in: context.path) {
            return .type(type)
        }
        if context.family == .swift, let type = typeNames.aliases[text] {
            return .type(type)
        }
        if context.family == .script, imports.contains(text) {
            return importedScriptValues[text].map { .scriptImportedType($0, isStatic: true) } ?? .opaque
        }
        if typeNames.declared[context.family]?.contains(text) == true {
            return context.family == .script ? .scriptType(text, isStatic: true) : .type(text)
        }
        if imports.contains(text) || MemberImports.globals(of: context.family).contains(text) {
            return .opaque
        }
        guard text.first?.isUppercase == true else { return .variable(text) }
        return context.family == .script ? .scriptType(text, isStatic: true) : .type(text)
    }

    private func pythonBoundReceiver(_ name: String, binding: MemberReceiverBindings.Binding) -> MemberReceiver {
        guard var imported = PythonReceiverFlow.constructor(name, binding: { _ in binding }).pythonImport else {
            return .opaque
        }
        imported.classOnly = true
        return .pythonImportedType(imported)
    }

    private func qualifiedType(endingAt index: Int, in tokens: [SyntaxNode], context: Context) -> String? {
        let family = context.family
        guard family == .swift || !importNamespaces.isEmpty,
              MemberReferences.identifier(tokens[index].text).first?.isUppercase == true
        else { return nil }
        var first = index
        while first >= 2, tokens[first - 1].text == ".", tokens[first - 2].isNamed,
              MemberReferences.isIdentifier(MemberReferences.identifier(tokens[first - 2].text))
        {
            if family == .swift, MemberReferences.identifier(tokens[first - 2].text).first?.isUppercase != true {
                break
            }
            first -= 2
        }
        guard first != index else { return nil }
        let root = MemberReferences.identifier(tokens[first].text)
        guard !context.bindings.contains(root, at: tokens[first].range.start.utf16Offset) else { return nil }
        let name = tokens[first ... index].map { MemberReferences.identifier($0.text) }.joined()
        if family == .swift {
            let knownRoot = typeNames.declared[.swift]?.contains(root) == true || imports.contains(root)
                || context.selfNames.contains(root) || MemberIndex.swiftModule(ofPath: context.path) == root
            return knownRoot && textNamesType(tokens[index], family: family) ? name : nil
        }
        if family == .script, let facts = scriptFacts {
            guard let binding = facts.importBindings[root], binding.name == nil else { return nil }
        }
        guard first == 0 || tokens[first - 1].text != ".",
              importNamespaces.contains(where: { name.hasPrefix($0 + ".") })
        else { return nil }
        return name
    }

    private func textNamesType(_ token: SyntaxNode, family: MemberFamily) -> Bool {
        let name = MemberReferences.identifier(token.text)
        return typeNames.declared[family]?.contains(name) == true || name.first?.isUppercase == true
    }
}

extension MemberReader {
    /// The type of the call that ends at `close`: a constructor such as `Canvas()` or `new Canvas()`, or a callable
    /// whose every declaration in the analyzed files returns the same type name.
    ///
    /// It scans back to the matching `(`, so the work is the call's length.
    private func callResult(endingAt close: Int, in tokens: [SyntaxNode], context: Context) -> MemberReceiver {
        var depth = 0
        var index = close
        while index >= 0 {
            if tokens[index].text == ")", !tokens[index].isNamed {
                depth += 1
            } else if Self.opensParenthesis(tokens[index]) {
                depth -= 1
                if depth == 0 {
                    break
                }
            }
            index -= 1
        }
        guard index > 0, tokens[index - 1].isNamed else { return .opaque }
        let family = context.family
        let token = tokens[index - 1]
        let callee = token.text
        if family == .script || family == .python {
            let rooted = Self.dottedRoot(endingAt: index - 1, in: tokens)
            let start = rooted ?? Self.dottedStart(endingAt: index - 1, in: tokens)
            let root = tokens[start]
            let name = tokens[start ..< index].map(\.text).joined()
            let offset = root.range.start.utf16Offset
            let local = context.bindings.binding(named: root.text, at: offset)
            if family == .script, start > 0, tokens[start - 1].kind == "new" {
                if let binding = local {
                    return start == index - 1
                        ? binding.scriptClassDeclaration.map { .scriptLocalClass($0, isStatic: false) } ?? .opaque
                        : .opaque
                }
                return .scriptType(name, isStatic: false)
            }
            if family == .python, rooted != nil,
               let binding = local ?? context.pythonNamespace.binding(root.text, at: offset),
               binding.pythonImport != nil || binding.pythonModuleClass != nil || callee.first?.isUppercase == true
            {
                let hint = PythonReceiverFlow.constructor(name) { _ in binding }
                return hint.pythonImport.map(MemberReceiver.pythonImportedType) ?? hint.type.map(MemberReceiver.type)
                    ?? .opaque
            }
        }
        if family == .swift, let type = typeNames.aliases[callee] {
            return .type(type)
        }
        if typeNames.declared[family]?.contains(callee) == true || family != .go && callee.first?.isUppercase == true {
            return family == .script ? .scriptType(callee, isStatic: false) : .type(callee)
        }
        return typeNames.result(of: callee, family: family).map {
            family == .script ? .scriptType($0, isStatic: false) : .type($0)
        } ?? .opaque
    }

    private static func dottedStart(endingAt index: Int, in tokens: [SyntaxNode]) -> Int {
        var first = index
        while first >= 2, tokens[first - 1].text == ".", tokens[first - 2].isNamed,
              MemberReferences.isIdentifier(tokens[first - 2].text)
        {
            first -= 2
        }
        return first
    }

    /// The first token of the dotted name that ends at `index`, or nil when that name is an attribute of an earlier
    /// result, as `Panel` is in `factory().Panel`, which no binding in scope can name.
    static func dottedRoot(endingAt index: Int, in tokens: [SyntaxNode]) -> Int? {
        let first = dottedStart(endingAt: index, in: tokens)
        return first == 0 || tokens[first - 1].text != "." ? first : nil
    }

    /// Whether the token opens what a plain `)` closes: `(`, or a Swift string interpolation's `\(` or `\#(`. A `(`
    /// inside a string literal is part of a named token, so it opens nothing.
    private static func opensParenthesis(_ token: SyntaxNode) -> Bool {
        token.isNamed ? token.kind == "raw_str_interpolation_start" : token.text == "(" || token.text == "\\("
    }
}
