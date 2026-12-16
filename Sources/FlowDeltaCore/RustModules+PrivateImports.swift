package extension RustModules.Module {
    /// Whether this module lies inside `ancestor` in the same crate, where `ancestor`'s private imports and globs
    /// can be named.
    func isStrictDescendant(of ancestor: Self) -> Bool {
        crate == ancestor.crate && path.count > ancestor.path.count && path.starts(with: ancestor.path)
    }

    /// Whether this module is `ancestor` or lies inside it, where `ancestor`'s private items, imports and globs can
    /// be named, as a module always names its own.
    func isWithin(_ ancestor: Self) -> Bool {
        self == ancestor || isStrictDescendant(of: ancestor)
    }

    /// The innermost module containing both, or `nil` across crates.
    internal func commonAncestor(with other: Self) -> Self? {
        guard crate == other.crate else { return nil }
        return .init(crate: crate, path: zip(path, other.path).prefix { $0 == $1 }.map(\.0))
    }
}

package extension RustModules.Index {
    func declaresRustValue(_ name: String, in module: RustModules.Module) -> Bool {
        valueBindings[.init(crate: module.crate, path: module.path + [name])] != nil
    }

    /// Resolve value names at each glob's source. Local declarations and explicit bindings take precedence there.
    func globbedRustScopes(
        named name: String, in modules: Set<RustModules.Module>, reader: RustModules.Module
    ) -> [String: Set<RustModules.Module>] {
        var scopes: [String: Set<RustModules.Module>] = [:]
        var pending = modules.map { RustValueLookup(name: name, module: $0, reader: reader) }
        var visited: Set<RustValueLookup> = []
        while let entry = pending.popLast() {
            guard visited.insert(entry).inserted else { continue }
            let (name, module, reader) = (entry.name, entry.module, entry.reader)
            let value = RustModules.Module(crate: module.crate, path: module.path + [name])
            if let declarations = valueBindings[value] {
                if declarations.contains(where: { $0.allows(reader, from: module) }) {
                    scopes[name, default: []].insert(module)
                }
                continue
            }
            let imports = moduleImports[module, default: []]
            let inside = reader?.isWithin(module) == true
            let visible = inside ? imports : exports[module, default: []]
            func expand(_ path: [String], file: String, absolute: Bool) -> Set<RustModules.Module> {
                let bindings = imports.filter { $0.file == file }.map(\.entry)
                return qualifierModules(path, from: module, imports: bindings, absolute: absolute)
            }
            let explicit = visible.filter {
                $0.entry.local == name && ($0.entry.visibility?.allows(reader, from: module) ?? true)
            }
            var hasValueImport = false
            for located in explicit {
                guard let declared = located.entry.path.last else { continue }
                let parents = expand(
                    Array(located.entry.path.dropLast()),
                    file: located.file,
                    absolute: located.entry.absolute
                )
                let typeOnly = !parents.isEmpty && parents.allSatisfy { parent in
                    let target = RustModules.Module(crate: parent.crate, path: parent.path + [declared])
                    return valueBindings[target] == nil && (typePaths.contains(target) || declaresModule(target))
                }
                guard !typeOnly else { continue }
                hasValueImport = true
                pending.append(contentsOf: parents.map {
                    RustValueLookup(name: declared, module: $0, reader: module)
                })
            }
            guard !hasValueImport else { continue }
            let audience = reader?.commonAncestor(with: module)
            for located in traitExportGlobs[module, default: []]
                where located.entry.visibility?.allows(reader, from: module) ?? true
            {
                let targets = expand(located.entry.path, file: located.file, absolute: located.entry.absolute)
                pending.append(contentsOf: targets.map { RustValueLookup(name: name, module: $0, reader: audience) })
            }
        }
        return scopes
    }
}

private struct RustValueLookup: Hashable {
    let name: String
    let module: RustModules.Module
    let reader: RustModules.Module?
}
