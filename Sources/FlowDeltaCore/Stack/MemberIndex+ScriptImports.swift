extension MemberIndex {
    static func indexScriptImports(
        in pathReaders: inout [Side: [ExactPath: MemberReader]],
        paths: [Side: ScriptModulePaths],
        tables: [Side: MemberDeclarationTables]
    ) {
        for side in [Side.base, .target] {
            let readers = pathReaders[side] ?? [:]
            guard let paths = paths[side], let declarations = tables[side] else { continue }
            for (file, var reader) in readers where SourceLanguage(path: file.path).map(MemberFamily.init) == .script {
                let path = file.path
                for name in Set(reader.scriptTypeImports.flatMap(\.names.keys)) {
                    reader.importedScriptTypes[name] = Self.scriptTypeOrigins(
                        from: path, written: name, reader: reader, readers: readers, paths: paths, tables: declarations
                    )
                }
                for (local, binding) in reader.scriptFacts?.importBindings ?? [:] {
                    guard binding.kind == .esModule, let name = binding.name else { continue }
                    let origins = Self.scriptTypeOrigins(
                        starts: [(binding.module, [name])],
                        from: path,
                        readers: readers,
                        paths: paths,
                        tables: declarations
                    ).filter { SourcePathRole.isTest(path) || !$0.isTest }
                    if origins.count == 1 {
                        reader.importedScriptValues[local] = origins.first
                    }
                }
                pathReaders[side]?[file] = reader
            }
        }
    }

    /// Resolve augmentation names using the original modules and their export routes before indexing their members.
    static func indexScriptAugmentations(
        in readers: [Side: [ExactPath: MemberReader]],
        entities: [Side: [ExactPath: [SourceEntity]]],
        paths: [Side: ScriptModulePaths]
    ) -> [Side: ScriptModulePaths] {
        var result = paths
        for (side, entry) in readers {
            guard var modules = paths[side], entry.values.contains(where: { $0.scriptFacts?.hasAugmentations == true })
            else { continue }
            var original = MemberDeclarationTables()
            var pending: [ExactPath: Set<[String]>] = [:]
            for (file, declarations) in entities[side] ?? [:]
                where SourceLanguage(path: file.path).map(MemberFamily.init) == .script
            {
                let facts = entry[file]?.scriptFacts
                for entity in declarations where entity.kind == .type {
                    let type = indexedTypePath(of: entity, facts: facts)
                    if facts?.isModule == true,
                       facts?.ambientModule(at: entity.range.start.utf16Offset) != nil
                    {
                        if type.count > 1 {
                            pending[file, default: []].insert(Array(type.prefix(2)))
                        }
                    } else {
                        original.definitionScopes[.script, default: [:]][type, default: []]
                            .insert(MemberScope(of: entity, family: .script, side: side, typePath: type))
                    }
                }
            }
            // Search the unmodified module index so each resolution sees the same original declarations.
            guard let originalPaths = paths[side] else { continue }
            for (file, names) in pending {
                let path = file.path
                for raw in names {
                    let specifier = String(raw[0].dropFirst().dropLast())
                    var metadata: Set<ScriptTypeOrigin> = []
                    let found = scriptTypeOrigins(
                        starts: [(specifier, [raw[1]])],
                        from: path,
                        readers: entry,
                        paths: originalPaths,
                        tables: original,
                        recordMetadata: { origin in
                            if SourcePathRole.isTest(path) || !SourcePathRole.isTest(origin.path) {
                                metadata.insert(origin)
                            }
                        }
                    ).filter { SourcePathRole.isTest(path) || !$0.isTest }
                    let origins = Set(found.map { ScriptTypeOrigin(path: $0.path, typePath: $0.typePath) })
                    let originals = origins.union(metadata)
                    if originals.isEmpty, MemberImports.scriptModuleStems(for: specifier, importedBy: path) == nil,
                       originalPaths.sources(of: specifier, from: path).isEmpty
                    {
                        modules.recordExternalAugmentation(specifier, in: path)
                    } else {
                        modules.mergeAugmentation(raw, in: path, into: originals)
                    }
                }
            }
            result[side] = modules
        }
        return result
    }

    func canSeeScriptType(_ typePath: [String], in path: String, from scope: MemberScope, named name: String?)
        -> Bool
    {
        guard let exported = typePath.first else { return false }
        let isDeclaredModule = exported.hasPrefix("\"")
        if let members = scriptModulePaths[scope.side]?.mergedPaths[exported] {
            guard members.contains(path), scope.isTest || !SourcePathRole.isTest(path) else { return false }
            if scope.typePath.first == exported || scriptModulePaths[scope.side]?.sourceFiles[exported] == scope.path
                || scriptModulePaths[scope.side]?.canNameAugmentedSibling(typePath, from: scope) == true
            {
                return true
            }
            guard let entry = readers[scope.side]?[ExactPath(scope.path)] else { return false }
            let origins = scriptTypeOrigins(named: name, from: scope, reader: entry)
            return origins.contains { $0.typePath == typePath }
        }
        if ExactPath.isSame(path, as: scope.path), !isDeclaredModule || scope.typePath.first == exported {
            return true
        }
        let declaring = units(declaring: typePath, in: scope)
        guard isDeclaredModule || !declaring.contains(scope.path) else { return false }
        let readers = readers[scope.side] ?? [:]
        if !isDeclaredModule, let definer = readers[ExactPath(path)],
           definer.isAmbientScript || definer.scriptGlobalTypes.contains(typePath)
        {
            return name == nil || name == exported
        }
        guard let entry = readers[ExactPath(scope.path)] else { return false }
        let origins = scriptTypeOrigins(named: name, from: scope, reader: entry)
        return Set(origins.filter { $0.typePath == typePath }.map(\.path)) == [path]
    }

    func scriptTypeOrigins(named name: String?, from scope: MemberScope, reader: MemberReader) -> Set<MemberScope> {
        if let name, let cached = reader.importedScriptTypes[name] {
            return cached.filter { scope.isTest || !$0.isTest }
        }
        guard let paths = scriptModulePaths[scope.side] else { return [] }
        let tables = propertyTables(for: scope)
        return Self.scriptTypeOrigins(
            from: scope.path,
            written: name,
            reader: reader,
            readers: readers[scope.side] ?? [:],
            paths: paths,
            tables: tables
        )
    }

    private static func scriptTypeOrigins(
        from path: String,
        written: String?,
        reader: MemberReader,
        readers: [ExactPath: MemberReader],
        paths: ScriptModulePaths,
        tables: MemberDeclarationTables
    ) -> Set<MemberScope> {
        let starts = reader.scriptTypeImports.flatMap { statement in
            (scriptNames(from: statement, written: written, reader: reader) ?? []).map { (statement.module, $0) }
        }
        return scriptTypeOrigins(starts: starts, from: path, readers: readers, paths: paths, tables: tables)
    }

    private static func scriptTypeOrigins(
        starts: [(String, [String])],
        from path: String,
        readers: [ExactPath: MemberReader],
        paths: ScriptModulePaths,
        tables: MemberDeclarationTables,
        recordMetadata: ((ScriptTypeOrigin) -> Void)? = nil
    ) -> Set<MemberScope> {
        struct Search: Hashable {
            let path: String
            let names: [String]
        }
        var found: Set<MemberScope> = []
        func sources(_ module: String, from importer: String, names: [String]) -> [Search] {
            if let units = paths.ambient[module] {
                let typePath = [ambientModuleComponent(module)] + names
                found.formUnion((tables.definitionScopes[.script]?[typePath] ?? []).filter { units.contains($0.path) })
            }
            return paths.sources(of: module, from: importer).map { Search(path: $0, names: names) }
        }
        var pending = starts.flatMap { sources($0.0, from: path, names: $0.1) }
        var visited: Set<Search> = []
        while let candidate = pending.popLast() {
            guard visited.insert(candidate).inserted, let reader = readers[ExactPath(candidate.path)],
                  let first = candidate.names.first
            else { continue }
            let rest = Array(candidate.names.dropFirst())
            let exports = reader.scriptExport(named: first, followedBy: rest)
            if let local = exports.local {
                let typePath = paths.canonicalTypePath([local] + rest, in: candidate.path)
                let definitions = tables.definitionScopes[.script]?[typePath] ?? []
                let originals = definitions.filter { ExactPath.isSame($0.path, as: candidate.path) }
                if !originals.isEmpty {
                    found.formUnion(originals)
                } else if let qualifier = typePath.first, paths.sourceFiles[qualifier] == candidate.path {
                    found.formUnion(definitions)
                } else if reader.hasSupplementalScriptExports, reader.scriptLocalExports[first] != nil, rest.isEmpty {
                    recordMetadata?(ScriptTypeOrigin(path: candidate.path, typePath: typePath))
                }
            }
            for reexport in exports.reexports {
                pending += sources(reexport.module, from: candidate.path, names: reexport.names)
            }
        }
        return found
    }

    static func scriptNames(
        from statement: MemberModuleImport, written: String?, reader: MemberReader
    ) -> Set<[String]>? {
        if let written {
            let parts = written.split(separator: ".").map(String.init)
            guard let first = parts.first else { return nil }
            if let name = statement.names[first] {
                return [[name] + parts.dropFirst()]
            }
            if parts.count > 1, statement.namespaces.contains(first) {
                return [Array(parts.dropFirst())]
            }
            return nil
        }
        let qualified = statement.namespaces.flatMap { reader.qualifiedNames[$0] ?? [] }
        let names = Set(statement.names.values.map { [$0] }).union(qualified.map { [$0] })
        return names.isEmpty ? nil : names
    }

    // The units that declare the type on the scope's side: Swift modules' directories, TypeScript, JavaScript and
    // Python files, and Go package directories.
}

struct ScriptTypeOrigin: Hashable {
    let path: String
    let typePath: [String]
}

struct ScriptModulePaths: Sendable {
    let stems: [String: Set<String>]
    let suffixes: [String: Set<String>]
    private(set) var ambient: [String: Set<String>]
    /// Physical declaration files for one merged module or augmented type, keyed by the type path qualifier.
    private(set) var mergedPaths: [String: Set<String>]
    private(set) var sourceFiles: [String: String] = [:]
    private var canonicalPaths: [String: [[String]: [String]]] = [:]

    init(readers: [ExactPath: MemberReader]) {
        var ambient: [String: Set<String>] = [:]
        for (path, reader) in readers {
            guard let facts = reader.scriptFacts, !facts.isModule else { continue }
            for module in facts.ambientModules.keys {
                ambient[module, default: []].insert(path.path)
            }
        }
        self.ambient = ambient
        mergedPaths = Dictionary(uniqueKeysWithValues: ambient.map {
            (MemberIndex.ambientModuleComponent($0.key), $0.value)
        })
        let paths = readers.keys.map(\.path)
        var stems: [String: Set<String>] = [:]
        var suffixes: [String: Set<String>] = [:]
        for path in paths where SourceLanguage(path: path).map(MemberFamily.init) == .script {
            let stem = MemberImports.scriptStem(of: path)
            stems[stem, default: []].insert(path)
            let spellings = stem.hasSuffix("/index") ? [stem, String(stem.dropLast("/index".count))] : [stem]
            for spelling in spellings {
                suffixes[spelling, default: []].insert(path)
                for slash in spelling.indices where spelling[slash] == "/" {
                    suffixes[String(spelling[spelling.index(after: slash)...]), default: []].insert(path)
                }
            }
        }
        self.stems = stems
        self.suffixes = suffixes
    }

    func canonicalTypePath(_ path: [String], in file: String) -> [String] {
        if path.count > 1, let canonical = canonicalPaths[file]?[Array(path.prefix(2))] {
            return canonical + path.dropFirst(2)
        }
        if let root = path.first, let canonical = canonicalPaths[file]?[[root]] {
            return canonical + path.dropFirst()
        }
        return path
    }

    mutating func recordExternalAugmentation(_ module: String, in path: String) {
        ambient[module, default: []].insert(path)
        mergedPaths[MemberIndex.ambientModuleComponent(module), default: []].insert(path)
    }

    func siblingTypePath(_ name: [String], in scope: MemberScope) -> [String]? {
        guard let module = augmentationModule(of: scope) else { return nil }
        return canonicalTypePath([module] + name, in: scope.path)
    }

    func canNameAugmentedSibling(_ type: [String], from scope: MemberScope) -> Bool {
        guard let module = augmentationModule(of: scope) else { return false }
        return (canonicalPaths[scope.path] ?? [:]).contains { raw, canonical in
            raw.first == module && type.starts(with: canonical)
        }
    }

    private func augmentationModule(of scope: MemberScope) -> String? {
        let qualifiers = Set((canonicalPaths[scope.path] ?? [:]).compactMap { raw, canonical -> String? in
            guard let module = raw.first, module.hasPrefix("\""), scope.typePath.starts(with: canonical) else {
                return nil
            }
            return module
        })
        return qualifiers.count == 1 ? qualifiers.first : nil
    }

    mutating func mergeAugmentation(_ name: [String], in file: String, into originals: Set<ScriptTypeOrigin>) {
        guard let original = originals.first, let root = original.typePath.first else { return }
        let canonical: [String]
        if root.hasPrefix("\""), originals.allSatisfy({ $0.typePath == original.typePath }) {
            canonical = original.typePath
        } else {
            guard originals.count == 1 else { return }
            // The qualifier also distinguishes two same-named types augmented in one file.
            let qualifier = StableID(namespace: "script-type-origin", components: [original.path, root]).rawValue
            canonical = [qualifier] + original.typePath
            canonicalPaths[original.path, default: [:]][original.typePath] = canonical
            sourceFiles[qualifier] = original.path
        }
        guard let qualifier = canonical.first else { return }
        canonicalPaths[file, default: [:]][name] = canonical
        mergedPaths[qualifier, default: []].formUnion([original.path, file])
    }

    func sources(of module: String, from path: String) -> Set<String> {
        if let names = MemberImports.scriptModuleStems(for: module, importedBy: path) {
            return names.reduce(into: []) { $0.formUnion(stems[$1] ?? []) }
        }
        guard let spelling = MemberImports.scriptModuleSuffix(for: module) else { return [] }
        return suffixes[spelling] ?? []
    }
}
