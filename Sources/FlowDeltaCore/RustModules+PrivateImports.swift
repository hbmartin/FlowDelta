extension RustModules.Module {
    /// Whether this module lies inside `ancestor` in the same crate, where `ancestor`'s private imports and globs
    /// can be named.
    package func isStrictDescendant(of ancestor: Self) -> Bool {
        crate == ancestor.crate && path.count > ancestor.path.count && path.starts(with: ancestor.path)
    }

    /// The innermost module containing both, or `nil` across crates.
    func commonAncestor(with other: Self) -> Self? {
        guard crate == other.crate else { return nil }
        return .init(crate: crate, path: zip(path, other.path).prefix { $0 == $1 }.map(\.0))
    }
}

package extension RustModules.Index {
    /// The modules that can declare a free function `reader` names `name` through globs of `modules`, by the name
    /// it is declared under: the glob modules themselves, and, for each one `reader` lies inside, its private
    /// imports of the name and the modules its own globs read, as long as every module on the way also lies inside
    /// each module whose private names it forwards.
    func globbedRustScopes(
        named name: String, in modules: Set<RustModules.Module>, reader: RustModules.Module
    ) -> [String: Set<RustModules.Module>] {
        var scopes = [name: modules]
        var pending = modules.map { (module: $0, audience: Optional(reader)) }
        var visited: Set<[RustModules.Module]> = []
        while let (module, audience) = pending.popLast() {
            guard let audience, audience.isStrictDescendant(of: module), visited.insert([module, audience]).inserted
            else { continue }
            let imports = moduleImports[module, default: []]
            func expand(_ path: [String], file: String, absolute: Bool) -> Set<RustModules.Module> {
                let visible = imports.filter { $0.file == file }.map(\.entry)
                return qualifierModules(path, from: module, imports: visible, absolute: absolute)
            }
            for located in imports where located.entry.local == name {
                guard let declared = located.entry.path.last else { continue }
                let parents = Array(located.entry.path.dropLast())
                scopes[declared, default: []].formUnion(
                    expand(parents, file: located.file, absolute: located.entry.absolute)
                )
            }
            let forwarded = audience.commonAncestor(with: module)
            for located in moduleGlobs[module, default: []] {
                let targets = expand(located.entry.path, file: located.file, absolute: located.entry.absolute)
                scopes[name, default: []].formUnion(targets)
                pending.append(contentsOf: targets.map { (module: $0, audience: forwarded) })
            }
        }
        return scopes
    }
}
