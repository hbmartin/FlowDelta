package struct ScriptModuleFacts: Sendable {
    enum Scope: Sendable {
        case ambient, module, uncertain
    }

    package enum ImportKind: Hashable, Sendable {
        case esModule, typeOnly, wholeRequire, destructuredRequire, requireProperty
    }

    package struct ImportBinding: Equatable, Sendable {
        package let module: String
        package let name: String?
        package let kind: ImportKind
    }

    var scope: Scope

    package var imports: [(MemberModuleImport, ImportKind)] = []
    package var importBindings: [String: ImportBinding] = [:]
    private var typeImportBindings: [String: ImportBinding] = [:]
    var explicitLocalExportNames: Set<String> = []
    var reexports: [MemberModuleImport] = []
    package var localExports: [String: String] = [:]
    package var runtimeLocalExports: [String: String] = [:]
    package var hasCommonJSWrites = false
    package struct ExportTarget: Hashable, Sendable {
        package let name: String
        package var declarationOffset: Int?

        package init(name: String, declarationOffset: Int? = nil) {
            self.name = name
            self.declarationOffset = declarationOffset
        }
    }

    package var commonJSRoot: ExportTarget?
    package var commonJSPropertyTargets: [String: ExportTarget] = [:]
    /// Every property a CommonJS write may have set, whether or not its value is known.
    package var commonJSWrittenProperties: Set<String> = []
    /// Whether a replacement can hide declarations elsewhere in the file.
    package var commonJSHasReplacement = false
    package var commonJSExport: String? {
        commonJSRoot?.name
    }

    /// What `require`'s result exposes as the property: its known CommonJS value, else the file's declaration of
    /// that name unless a write may have set the property otherwise or the surface is known to lack it.
    package func commonJSMember(_ name: String) -> ExportTarget? {
        if let target = commonJSPropertyTargets[name] {
            return target
        }
        guard hasCommonJSWrites else {
            return (isModule ? runtimeLocalExports[name] : name).map { ExportTarget(name: $0) }
        }
        return commonJSHasReplacement || commonJSWrittenProperties.contains(name) ? nil : ExportTarget(name: name)
    }

    package var commonJSProperties: [String: String] {
        commonJSPropertyTargets.mapValues(\.name)
    }

    var globalRanges: [Range<Int>] = []
    var ambientModules: [String: [Range<Int>]] = [:]
    private struct TypeParameterScope: Hashable {
        let range: Range<Int>
        let parent: Int?
    }

    private var typeParameterScopes: [String: [TypeParameterScope]] = [:]

    init(scope: Scope = .ambient) {
        self.scope = scope
    }

    var hasAugmentations: Bool {
        isModule && !ambientModules.isEmpty
    }

    mutating func recordTypeParameter(_ name: String, in range: Range<Int>) {
        let parent = Self.enclosingTypeParameter(in: typeParameterScopes[name] ?? [], at: range.lowerBound)
        typeParameterScopes[name, default: []].append(TypeParameterScope(range: range, parent: parent))
    }

    private static func enclosingTypeParameter(in scopes: [TypeParameterScope], at offset: Int) -> Int? {
        var index = scopes.indices.last
        while let current = index, !scopes[current].range.contains(offset) {
            index = scopes[current].parent
        }
        return index
    }

    func typeParameterScope(_ name: String, at offset: Int) -> Range<Int>? {
        guard let scopes = typeParameterScopes[name] else { return nil }
        var low = 0
        var high = scopes.count
        while low < high {
            let middle = (low + high) / 2
            if scopes[middle].range.lowerBound <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        // The last scope to start may have ended. Only an ancestor can still contain the offset.
        var index = low > 0 ? low - 1 : nil
        while let current = index {
            let scope = scopes[current]
            if scope.range.contains(offset) {
                return scope.range
            }
            index = scope.parent
        }
        return nil
    }

    func ambientModule(at offset: Int) -> String? {
        ambientModules.first { $0.value.contains { $0.contains(offset) } }?.key
    }

    var activeImports: [MemberModuleImport] {
        filteredImports(preferTypes: false)
    }

    var typeLookupImports: [MemberModuleImport] {
        filteredImports(preferTypes: true)
    }

    private func filteredImports(preferTypes: Bool) -> [MemberModuleImport] {
        imports.compactMap { statement, kind in
            if statement.names.isEmpty, statement.namespaces.isEmpty {
                return statement
            }
            func lookup(_ local: String) -> ImportBinding? {
                if preferTypes {
                    return typeBinding(local)
                }
                return kind == .typeOnly ? typeImportBindings[local] : importBindings[local]
            }
            var active = statement
            active.names = statement.names.filter {
                lookup($0.key) == ImportBinding(module: statement.module, name: $0.value, kind: kind)
            }
            active.namespaces = statement.namespaces.filter {
                lookup($0) == ImportBinding(module: statement.module, name: nil, kind: kind)
            }
            return active.names.isEmpty && active.namespaces.isEmpty ? nil : active
        }
    }

    private func typeBinding(_ local: String) -> ImportBinding? {
        typeImportBindings[local] ?? importBindings[local]
    }

    mutating func recordImport(_ entry: (MemberModuleImport, ImportKind)) {
        let (statement, kind) = entry
        imports.append(entry)
        var bindings = statement.names.mapValues { ImportBinding(module: statement.module, name: $0, kind: kind) }
        for local in statement.namespaces {
            bindings[local] = ImportBinding(module: statement.module, name: nil, kind: kind)
        }
        if kind == .typeOnly {
            typeImportBindings.merge(bindings) { _, latest in latest }
        } else {
            importBindings.merge(bindings) { _, latest in latest }
        }
    }

    var exportSurface: (reexports: [MemberModuleImport], localNames: Set<String>, localExports: [String: String]) {
        var routes = reexports
        var locals = localExports
        for (exported, local) in localExports.sorted(by: { $0.key < $1.key }) {
            guard let binding = typeBinding(local), binding.kind == .esModule || binding.kind == .typeOnly else {
                continue
            }
            locals[exported] = nil
            if let name = binding.name {
                routes.append(MemberModuleImport(module: binding.module, names: [exported: name]))
            } else {
                routes.append(MemberModuleImport(module: binding.module, namespaces: [exported]))
            }
        }
        return (routes, explicitLocalExportNames, locals)
    }

    var isModule: Bool {
        scope == .module
    }
}
