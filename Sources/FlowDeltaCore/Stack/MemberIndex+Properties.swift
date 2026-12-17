extension MemberIndex {
    func propertyReceiver(
        _ member: String, on owner: MemberReceiver, isStatic: Bool, from scope: MemberScope
    ) -> MemberReceiver? {
        let tables = propertyTables(for: scope)
        if case let .scriptLocalClass(local, _) = owner {
            let properties = tables.scriptLocalProperties[local]?[member] ?? []
            return commonPropertyReceiver(
                properties.filter { $0.type.isStatic == isStatic },
                tables: tables,
                scope: scope
            )
        }
        let root: [String]
        let written: String?
        let exact: MemberScope?
        var rustCrate: String?
        switch owner {
        case let .type(name), let .scriptType(name, _):
            guard let path = resolve(type: name, in: scope) else { return nil }
            (root, written, exact) = (path, name, nil)
        case let .owner(path):
            (root, written, exact) = (path, nil, nil)
        case let .rustResult(result):
            guard let origin = rustResultOrigin(result, from: scope) else { return nil }
            (root, written, exact) = (origin.path, nil, nil)
            rustCrate = origin.crate
        case let .propertyType(declaration), let .scriptImportedType(declaration, _):
            (root, written, exact) = (declaration.typePath, nil, declaration)
        case let .pythonImportedType(imported):
            guard let declaration = pythonImportedScope(imported, from: scope) else { return nil }
            (root, written, exact) = (declaration.typePath, nil, declaration)
        default:
            return nil
        }
        let path = scope.family == .go ? goMemberOwner(member, receiver: root, scope: exact ?? scope) ?? root : root
        let visible = tables.properties[scope.family]?[path]?[member, default: []].filter { property in
            guard property.type.isStatic == isStatic || scope.family == .python && !isStatic else { return false }
            if let exact {
                return sameUnit(path: property.scope.path, as: exact)
            }
            return rustCrate.map { isRustCrate($0, at: property.scope.path, side: scope.side) }
                ?? canSee(type: path, in: property.scope.path, from: scope, named: written)
        } ?? []
        let candidates = scope.family == .python ? Self.pythonProperties(visible, isStatic: isStatic) : visible
        return commonPropertyReceiver(candidates, tables: tables, scope: scope)
    }

    private static func pythonProperties(_ visible: [LocatedProperty], isStatic: Bool) -> [LocatedProperty] {
        if isStatic {
            return visible.filter { !$0.type.pythonAnnotationOnly }
        }
        let instance = visible.filter { !$0.type.isStatic }
        if instance.isEmpty {
            return visible
        }
        if instance.contains(where: \.type.hasReceiver) {
            return instance
        }
        let annotations = visible.filter(\.type.pythonInstanceAnnotation)
        return annotations.isEmpty ? instance : annotations
    }

    private func commonPropertyReceiver(
        _ visible: [LocatedProperty], tables: MemberDeclarationTables, scope: MemberScope
    ) -> MemberReceiver? {
        let stated = visible.filter(\.type.isExplicit)
        let candidates: [LocatedProperty] = if scope.family == .python, !stated.isEmpty {
            visible.filter { $0.type.isExplicit || !$0.type.isStatic && $0.type.hasReceiver }
        } else {
            stated.isEmpty ? visible : stated
        }
        let types = candidates.compactMap { propertyValueReceiver(for: $0, tables: tables) }
        guard let first = types.first, types.count == candidates.count,
              types.allSatisfy({ identityAcrossRevisions(of: $0, side: scope.side)
                      == identityAcrossRevisions(of: first, side: scope.side) })
        else { return nil }
        return first
    }

    private func propertyValueReceiver(
        for property: LocatedProperty,
        tables: MemberDeclarationTables
    ) -> MemberReceiver? {
        if let imported = property.type.pythonImport {
            return pythonImportedScope(imported, from: property.scope).map(MemberReceiver.propertyType)
        }
        if let local = property.type.scriptClass {
            return .scriptLocalClass(local, isStatic: false)
        }
        guard let name = property.type.name, let type = resolve(type: name, in: property.scope) else { return nil }
        let definitions = tables.definitionScopes[property.scope.family]?[type] ?? []
        let matches = definitions.filter { canSee(type: type, in: $0.path, from: property.scope, named: name) }
        if property.scope.family == .script, let root = type.first,
           scriptModulePaths[property.scope.side]?.mergedPaths[root] != nil
        {
            return matches.min { ExactPath.precedes($0.path, $1.path) }.map(MemberReceiver.propertyType)
        }
        return matches.count == 1 ? matches.first.map(MemberReceiver.propertyType) : nil
    }

    package func pythonImportedScope(_ imported: PythonReceiverImport, from scope: MemberScope) -> MemberScope? {
        var visited: Set<MemberScope> = []
        return pythonImportedScope(imported, from: scope, visited: &visited)
    }

    private func pythonImportedScope(
        _ imported: PythonReceiverImport, from scope: MemberScope, visited: inout Set<MemberScope>
    ) -> MemberScope? {
        let tables = propertyTables(for: scope)
        let definitions = tables.definitionScopes[.python]?[imported.typePath] ?? []
        switch imported.origin {
        case let .alternatives(candidates):
            let resolved = candidates.compactMap { candidate -> MemberScope? in
                var branch = visited
                var query = candidate
                query.classOnly = imported.classOnly
                query.awaited = imported.awaited
                return pythonImportedScope(query, from: scope, visited: &branch)
            }
            guard resolved.count == candidates.count, Set(resolved).count == 1 else { return nil }
            return resolved.first
        case let .localClass(declaration):
            guard let definition = definitions.first(where: { ExactPath.isSame($0.path, as: declaration.path) }),
                  ownsPythonClass(imported.typePath, offset: declaration.offset, in: definition)
            else { return nil }
            return definition
        case let .module(module, nestedIn):
            return pythonModuleScope(
                imported, module: module, nestedIn: nestedIn, definitions: definitions, from: scope, visited: &visited
            )
        case let .methodResult(receiver, method):
            guard let owner = pythonImportedScope(receiver, from: scope, visited: &visited) else { return nil }
            return pythonInstanceMethodResult(method, on: owner, from: scope)
        }
    }

    /// The class that the method of the name returns when called on an instance of the owner: the annotated result
    /// of the undecorated, synchronous method that the owner or its nearest base declaring the name defines.
    private func pythonInstanceMethodResult(_ name: String, on owner: MemberScope, from scope: MemberScope)
        -> MemberScope?
    {
        guard let declaring = pythonInheritedOwner(of: name, declaration: owner, from: scope),
              let facts = pythonNamespaces[scope.side]?[ExactPath(declaring.path)]
        else { return nil }
        guard let declarations = pythonDeclarations[scope.side]?[ExactPath(declaring.path)],
              let types = declarations.types[declaring.typePath], types.count == 1, let type = types.first,
              let classFacts = facts.definitions.classes[type.range.start.utf16Offset]
        else { return nil }
        let methods = (declarations.methods[declaring.typePath]?[name] ?? []).filter {
            type.body.range.utf16Range.contains($0.range.start.utf16Offset)
                && classFacts.admitsMethod(name, at: $0.range.start.utf16Offset)
        }
        guard methods.count == 1, let method = methods.first,
              let callable = facts.definitions.callables[method.range.start.utf16Offset], callable.decorators.isEmpty,
              callable.effects.kind.exposesResult(awaited: false),
              let result = MemberDeclarations.resultType(of: method, language: .python)
        else { return nil }
        let origin = MemberScope(of: method, family: .python, side: scope.side)
        let offset = method.range.start.utf16Offset
        let namespace = facts.receiverNamespace.inExecutionOrder(true)
        if let root = result.split(separator: ".").first.map(String.init),
           let binding = namespace.binding(root, at: offset)
        {
            let hint = PythonReceiverFlow.constructor(result) { _ in binding }
            return hint.pythonImport.flatMap { pythonImportedScope($0, from: origin) }
        }
        if let root = result.split(separator: ".").first.map(String.init),
           facts.wildcardMayReplaceBinding(at: offset, after: nil) || namespace.callable(named: root, at: offset) != nil
        {
            return nil
        }
        return pythonResult(result, declaredIn: origin, from: scope)
    }

    private func pythonModuleScope(
        _ imported: PythonReceiverImport,
        module: String,
        nestedIn: String?,
        definitions: Set<MemberScope>,
        from scope: MemberScope,
        visited: inout Set<MemberScope>
    ) -> MemberScope? {
        let files = pythonModulePaths(module, from: scope)
        let classes = definitions.filter { files.contains($0.file) }
        if let nestedIn {
            let outer = module.split(separator: ".").last.map(String.init) ?? ""
            let typePath = [outer] + imported.typePath
            let nested = propertyTables(for: scope).definitionScopes[.python]?[typePath] ?? []
            let enclosing = pythonModulePaths(nestedIn, from: scope)
            let matches = nested.filter { enclosing.contains($0.file) }
            if !matches.isEmpty {
                guard matches.count == 1, let nested = matches.first else { return nil }
                switch pythonNamespaces[scope.side]?[nested.file]?.binding(outer) {
                case let .nestedClass(offset):
                    return ownsPythonClass(typePath, offset: offset, in: nested) ? nested : nil
                case .submodule:
                    break
                case .unknown, .callable:
                    return nil
                case nil:
                    // Use declaration evidence alone when there is no competing module class.
                    return classes.isEmpty ? nested : nil
                }
            } else {
                var enclosingType = PythonReceiverImport(module: nestedIn, typePath: typePath)
                enclosingType.classOnly = imported.classOnly
                enclosingType.awaited = imported.awaited
                if let (reexport, reading) = pythonReexport(enclosingType, in: enclosing, side: scope.side),
                   visited.insert(reading).inserted
                {
                    return pythonImportedScope(reexport, from: reading, visited: &visited)
                }
                if files.isEmpty, !imported.classOnly, let symbol = imported.typePath.first,
                   imported.typePath.count == 1, enclosing.count == 1, let path = enclosing.first?.path
                {
                    return pythonClassMethodResult(
                        symbol, owner: outer, path: path, from: scope, awaited: imported.awaited
                    )
                }
            }
        }
        if let (reexport, reading) = pythonReexport(imported, in: files, side: scope.side),
           visited.insert(reading).inserted
        {
            return pythonImportedScope(reexport, from: reading, visited: &visited)
        }
        if let symbol = imported.typePath.first, files.contains(where: {
            pythonNamespaces[scope.side]?[$0]?.receiverNamespace.endsUnknown(symbol) == true
        }) {
            return nil
        }
        return pythonClassOrFactory(imported, definitions: classes, in: files, from: scope)
    }

    private func pythonClassOrFactory(
        _ imported: PythonReceiverImport,
        definitions classes: Set<MemberScope>,
        in files: Set<ExactPath>,
        from scope: MemberScope
    ) -> MemberScope? {
        if imported.classOnly {
            return classes.count == 1 ? classes.first : nil
        }
        let factories = pythonFactories(in: files, typePath: imported.typePath, from: scope)
        if classes.count == 1, factories.isEmpty, !imported.awaited {
            return classes.first
        }
        guard classes.isEmpty, factories.count == 1, let factory = factories.first, let name = factory.result,
              pythonExecutionKind(at: factory.declarationOffset, path: factory.scope.path, side: scope.side)
              .exposesResult(awaited: imported.awaited)
        else { return nil }
        return pythonResult(name, declaredIn: factory.scope, from: scope)
    }

    private func pythonReexport(_ imported: PythonReceiverImport, in files: Set<ExactPath>, side: Side)
        -> (PythonReceiverImport, MemberScope)?
    {
        guard files.count == 1, let file = files.first, let name = imported.typePath.first,
              case let .symbol(origin, symbol) = pythonNamespaces[side]?[file]?.receiverNamespace
              .binding(name, at: 0)?.pythonImport
        else { return nil }
        let reading = MemberScope(path: file.path, family: .python, side: side, typePath: imported.typePath)
        var reexport = PythonReceiverImport(module: origin, typePath: [symbol] + imported.typePath.dropFirst())
        reexport.classOnly = imported.classOnly
        reexport.awaited = imported.awaited
        return (reexport, reading)
    }

    private func pythonClassMethodResult(
        _ symbol: String, owner: String, path: String, from scope: MemberScope, awaited: Bool
    ) -> MemberScope? {
        guard let facts = pythonNamespaces[scope.side]?[ExactPath(path)] else { return nil }
        let entities = entities(atPath: path, side: scope.side)
        let classes = entities.filter { $0.kind == .type && Self.typePath(of: $0) == [owner] }
        guard classes.count == 1, let type = classes.first else { return nil }
        let classFacts = facts.definitions.classes[type.range.start.utf16Offset]
        let methods = entities.filter {
            guard $0.kind == .method, $0.name == symbol, Self.typePath(of: $0) == [owner],
                  type.body.range.utf16Range.contains($0.range.start.utf16Offset),
                  let callable = facts.definitions.callables[$0.range.start.utf16Offset],
                  facts.bindsToItsClass(callable, at: $0.range.start.utf16Offset, in: classFacts),
                  classFacts?.admitsMethod(symbol, at: $0.range.start.utf16Offset) != false,
                  callable.effects.kind.exposesResult(awaited: awaited)
            else { return false }
            return true
        }
        guard methods.count == 1, let method = methods.first,
              let result = MemberDeclarations.resultType(of: method, language: .python) else { return nil }
        let declaration = MemberScope(of: method, family: .python, side: scope.side)
        return pythonResult(result, declaredIn: declaration, from: scope)
    }

    private func pythonExecutionKind(at offset: Int, path: String, side: Side) -> PythonExecutionKind {
        pythonNamespaces[side]?[ExactPath(path)]?.definitions.callables[offset]?.effects.kind ?? .synchronous
    }

    /// The files that the Python module, imported from the scope's file, can name, by their paths' bytes: a package's
    /// `__init__.py` in place of a module file of the same stem. The files at two spellings of one path are two files,
    /// and a relative module names only the one under its importer's spelling of its folder. The module's names take
    /// their NFKC form first, as Python reads them, so `cafe\u{301}` names only `caf\u{e9}.py`. The candidates, keyed
    /// by the names in the files' paths, are the files whose names are canonically that form; their bytes then pick.
    package func pythonModulePaths(_ module: String, from scope: MemberScope) -> Set<ExactPath> {
        let module = MemberImports.pythonModule(module)
        guard let last = module.split(separator: ".").last.map(String.init) else {
            guard !module.isEmpty else { return [] }
            let parts = scope.path.split(separator: "/")
            let parent = parts.dropLast(min(module.count, parts.count))
            let initializer = ExactPath((Array(parent) + ["__init__.py"]).joined(separator: "/"))
            return readers[scope.side]?[initializer] != nil &&
                (scope.isTest || !SourcePathRole.isTest(initializer.path))
                ? [initializer] : []
        }
        let matches = (pythonModuleCandidates[scope.side]?[last] ?? []).filter {
            (scope.isTest || !SourcePathRole.isTest($0.path))
                && MemberImports.module(module, importedBy: scope.path, is: $0.path, family: .python)
        }
        return matches.filter { file in
            let package = ExactPath(String(file.path.dropLast(3)) + "/__init__.py")
            return !file.path.hasSuffix(".py") || !matches.contains(package)
        }
    }

    private func pythonResult(_ name: String, declaredIn origin: MemberScope, from scope: MemberScope) -> MemberScope? {
        guard let result = resolve(type: name, in: origin) else { return nil }
        let visible = (propertyTables(for: scope).definitionScopes[.python]?[result] ?? []).filter {
            canSee(type: result, in: $0.path, from: origin, named: name)
        }
        let local = visible.filter { ExactPath.isSame($0.path, as: origin.path) }
        return local.count == 1 ? local.first : visible.count == 1 ? visible.first : nil
    }

    package func pythonInheritedOwner(
        of member: String, declaration: MemberScope, from scope: MemberScope
    ) -> MemberScope? {
        let tables = propertyTables(for: scope)
        var current = declaration
        var seen: Set<MemberScope> = []
        while seen.insert(current).inserted {
            guard let declarations = pythonDeclarations[scope.side]?[ExactPath(current.path)],
                  let types = declarations.types[current.typePath],
                  types.count == 1, let type = types.first,
                  let definitions = pythonNamespaces[scope.side]?[ExactPath(current.path)]?.definitions,
                  let facts = definitions.classes[type.range.start.utf16Offset],
                  !facts.shadows(member)
            else { return nil }
            if tables.members[.python]?[member]?.contains(current.typePath) == true,
               declarations.methods[current.typePath]?[member]?.contains(where: {
                   type.body.range.utf16Range.contains($0.range.start.utf16Offset)
                       && facts.admitsMethod(member, at: $0.range.start.utf16Offset)
               }) == true
            {
                return current
            }
            guard let base = facts.base else { return nil }
            let namespace = pythonNamespaces[scope.side]?[ExactPath(current.path)]?.receiverNamespace
                .inExecutionOrder(true)
            let hint = PythonReceiverFlow.constructor(base) {
                namespace?.binding($0, at: type.range.start.utf16Offset)
            }
            if let imported = hint.pythonImport, let resolved = pythonImportedScope(imported, from: current) {
                current = resolved
            } else if let name = hint.type, let resolved = pythonResult(name, declaredIn: current, from: scope) {
                current = resolved
            } else {
                return nil
            }
        }
        return nil
    }

    package func pythonClassShadows(_ member: String, in scope: MemberScope) -> Bool {
        guard let definitions = pythonNamespaces[scope.side]?[ExactPath(scope.path)]?.definitions else { return false }
        return entities(atPath: scope.path, side: scope.side).contains {
            $0.kind == .type && Self.typePath(of: $0) == scope.typePath
                && definitions.classes[$0.range.start.utf16Offset]?.shadows(member) == true
        }
    }

    package func pythonMethodIsEffective(_ name: String, at offset: Int, in scope: MemberScope) -> Bool {
        guard let definitions = pythonNamespaces[scope.side]?[ExactPath(scope.path)]?.definitions else { return true }
        let owner = entities(atPath: scope.path, side: scope.side).first {
            $0.kind == .type && Self.typePath(of: $0) == scope.typePath
                && $0.body.range.utf16Range.contains(offset)
        }
        guard let owner else { return true }
        return definitions.classes[owner.range.start.utf16Offset]?.admitsMethod(name, at: offset) != false
    }

    package func pythonLocalClassBody(_ imported: PythonReceiverImport, side: Side) -> Range<Int>? {
        guard case let .localClass(declaration) = imported.origin else { return nil }
        return entities(atPath: declaration.path, side: side).first {
            $0.kind == .type && $0.range.start.utf16Offset == declaration.offset
        }?.body.range.utf16Range
    }

    private func ownsPythonClass(_ typePath: [String], offset: Int, in scope: MemberScope) -> Bool {
        let entities = entities(atPath: scope.path, side: scope.side)
        guard let owner = entities.first(where: {
            $0.kind == .type && $0.name == typePath.first && $0.range.start.utf16Offset == offset
        }) else { return false }
        return typePath.count == 1 || entities.contains {
            $0.kind == .type && Self.typePath(of: $0) == typePath
                && owner.body.range.utf16Range.contains($0.range.start.utf16Offset)
        }
    }

    private func pythonFactories(in files: Set<ExactPath>, typePath: [String], from scope: MemberScope)
        -> Set<MemberTypeNames.PythonCallable>
    {
        guard typePath.count == 1, let symbol = typePath.first else { return [] }
        return (typeNames(on: scope.side).pythonCallables[symbol] ?? []).filter {
            (scope.isTest || !$0.scope.isTest)
                && files.contains($0.scope.file)
        }
    }

    enum ReceiverIdentity: Hashable {
        case receiver(MemberReceiver)
        case property(MemberFamily, [String], DeclarationUnit)
        case localClass(StableID, isStatic: Bool)
        case scriptImport([String], ExactPath, isStatic: Bool)
    }

    /// The unit that declares a receiver's type. A file is its path's bytes, so that the files at two spellings of one
    /// path declare two types.
    enum DeclarationUnit: Hashable {
        case file(ExactPath)
        case swiftModule(String)
        case goPackage(GoPackage)
        case rustCrate(String)
    }

    func identityAcrossRevisions(of receiver: MemberReceiver, side: Side) -> ReceiverIdentity {
        if case let .scriptLocalClass(local, isStatic) = receiver, let id = localScriptClasses.changes[side]?[local] {
            return .localClass(id, isStatic: isStatic)
        }
        if case let .scriptImportedType(scope, isStatic) = receiver {
            let identity = scriptTypeIdentity(of: scope)
            return .scriptImport(identity.type, identity.unit, isStatic: isStatic)
        }
        if case let .pythonImportedType(type) = receiver, case let .localClass(declaration) = type.origin {
            return .property(.python, type.typePath, .file(ExactPath(declaration.path)))
        }
        if case let .rustResult(result) = receiver {
            return rustResultOrigin(result, includingTests: true).map {
                .property(.rust, $0.path, .rustCrate($0.crate))
            } ?? .receiver(.opaque)
        }
        guard case let .propertyType(scope) = receiver else { return .receiver(receiver) }
        let unit: DeclarationUnit = switch scope.family {
        case .swift: Self.swiftUnit(ofPath: scope.path).map(DeclarationUnit.swiftModule) ?? .file(scope.file)
        case .go: typeNames(on: scope.side).goPackage(of: scope.path)
            .map(DeclarationUnit.goPackage) ?? .file(scope.file)
        case .script: .file(scriptTypeIdentity(of: scope).unit)
        case .python: .file(scope.file)
        case .rust: .rustCrate(Self.rustCrate(ofPath: scope.path))
        }
        let type = scope.family == .script ? scriptTypeIdentity(of: scope).type : scope.typePath
        return .property(scope.family, type, unit)
    }

    /// A script type's path without the qualifier of a merge, and the unit that declares it: its file, the file of the
    /// type that an augmentation merges into, or else the merge's qualifier.
    private func scriptTypeIdentity(of scope: MemberScope) -> (type: [String], unit: ExactPath) {
        guard let qualifier = scope.typePath.first, let paths = scriptModulePaths[scope.side],
              paths.mergedPaths[qualifier] != nil
        else { return (scope.typePath, scope.file) }
        if let source = paths.sourceFiles[qualifier] {
            return (Array(scope.typePath.dropFirst()), source)
        }
        return (scope.typePath, ExactPath(qualifier))
    }

    package func sameUnit(path: String, as declaration: MemberScope) -> Bool {
        switch declaration.family {
        case .swift:
            if let module = Self.swiftUnit(ofPath: declaration.path) {
                return Self.swiftUnit(ofPath: path) == module
            }
            if ExactPath.isSame(path, as: declaration.path) {
                return true
            }
            guard Self.swiftUnit(ofPath: path) == nil, declaration.isTest || !SourcePathRole.isTest(path)
            else { return false }
            let definitions = propertyTables(for: declaration).definitionScopes[.swift]?[declaration.typePath]
            return definitions == [declaration]
        case .go:
            return canSeeGoDeclaration(in: path, from: declaration)
        case .script:
            if let root = declaration.typePath.first,
               let paths = scriptModulePaths[declaration.side]?.mergedPaths[root]
            {
                return paths.contains(ExactPath(path))
            }
            return ExactPath.isSame(path, as: declaration.path)
        case .python:
            return ExactPath.isSame(path, as: declaration.path)
        case .rust:
            return sameRustCrate(in: path, as: declaration)
        }
    }
}
