extension MemberIndex {
    static func indexScriptImports(
        in pathReaders: inout [Side: [String: MemberReader]], tables: [Side: MemberDeclarationTables]
    ) -> [Side: ScriptModulePaths] {
        var modulePaths: [Side: ScriptModulePaths] = [:]
        for side in [Side.base, .target] {
            let readers = pathReaders[side] ?? [:]
            let paths = ScriptModulePaths(readers: readers)
            modulePaths[side] = paths
            guard let declarations = tables[side] else { continue }
            for (path, var reader) in readers where SourceLanguage(path: path).map(MemberFamily.init) == .script {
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
                pathReaders[side]?[path] = reader
            }
        }
        return modulePaths
    }

    func canSeeScriptType(_ typePath: [String], in path: String, from scope: MemberScope, named name: String?)
        -> Bool
    {
        guard let exported = typePath.first else { return false }
        let isDeclaredModule = exported.hasPrefix("\"")
        if path == scope.path, !isDeclaredModule || scope.typePath.first == exported {
            return true
        }
        let declaring = units(declaring: typePath, in: scope)
        guard isDeclaredModule || !declaring.contains(scope.path) else { return false }
        let readers = readers[scope.side] ?? [:]
        if !isDeclaredModule, let definer = readers[path],
           definer.isAmbientScript || definer.scriptGlobalTypes.contains(typePath)
        {
            return name == nil || name == exported
        }
        guard let entry = readers[scope.path] else { return false }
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
        readers: [String: MemberReader],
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
        readers: [String: MemberReader],
        paths: ScriptModulePaths,
        tables: MemberDeclarationTables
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
            guard visited.insert(candidate).inserted, let reader = readers[candidate.path],
                  let first = candidate.names.first
            else { continue }
            let rest = Array(candidate.names.dropFirst())
            let exports = reader.scriptExport(named: first, followedBy: rest)
            if let local = exports.local {
                let typePath = [local] + rest
                found.formUnion(tables.definitionScopes[.script]?[typePath]?.filter { $0.path == candidate.path } ?? [])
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

struct ScriptModulePaths: Sendable {
    let stems: [String: Set<String>]
    let suffixes: [String: Set<String>]
    let ambient: [String: Set<String>]

    init(readers: [String: MemberReader]) {
        var ambient: [String: Set<String>] = [:]
        for (path, reader) in readers {
            for module in reader.scriptFacts?.ambientModules.keys.map(\.self) ?? [] {
                ambient[module, default: []].insert(path)
            }
        }
        self.ambient = ambient
        let paths = readers.keys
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

    func sources(of module: String, from path: String) -> Set<String> {
        if let names = MemberImports.scriptModuleStems(for: module, importedBy: path) {
            return names.reduce(into: []) { $0.formUnion(stems[$1] ?? []) }
        }
        guard let spelling = MemberImports.scriptModuleSuffix(for: module) else { return [] }
        return suffixes[spelling] ?? []
    }
}
