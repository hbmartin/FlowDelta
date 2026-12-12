import FlowDeltaCore

/// Rust calls: a bare `total(x)` calls a free function in the caller's module, one a `use` names, or one a glob
/// `use` reads; a path `cart::total(x)` or `crate::cart::total(x)` calls a free function in the module the path
/// names, from the crate's root (`crate::`), the caller's module (`self::`) or its parents (`super::`), a child
/// module, a module a `use` names, or a crate of the analyzed files by its directory's name. `Type::f()` and
/// `Self::f()` call the type's callable, as a member call does. A path into another crate, such as `std::mem::take`,
/// calls the external node.
extension CallResolver {
    func resolveRustBare(_ site: CallSite, for caller: Caller) -> Resolved? {
        let module = RustModuleKey(of: caller.entity)
        let local = caller.candidates(named: site.name).filter { $0.isFree && $0.rustModule == module }
        if !local.isEmpty {
            return pick(local, for: site, as: .direct)
        }
        let uses = rustUses(of: caller)
        var found: [Callable] = []
        for imported in uses where imported.local == site.name {
            guard let name = imported.path.last else { continue }
            let modules = Set(rustModules(Array(imported.path.dropLast()), from: module, uses: uses))
            found += caller.candidates(named: name).filter { callable in
                callable.isFree && callable.rustModule.map(modules.contains) == true
            }
        }
        let inline = RustModules.inlineModules(of: caller.entity)
        for glob in caller.fileImports.rustGlobs where glob.module == inline {
            let modules = Set(rustModules(glob.path, from: module, uses: uses))
            found += caller.candidates(named: site.name).filter { callable in
                callable.isFree && callable.rustModule.map(modules.contains) == true
            }
        }
        return pick(found, for: site, as: .direct)
    }

    /// The names the `use` declarations of the caller's own module bind: a `use` in a file's inline `mod` binds
    /// only inside it, and one outside binds nothing inside it.
    private func rustUses(of caller: Caller) -> [RustModules.Import] {
        let inline = RustModules.inlineModules(of: caller.entity)
        return caller.fileImports.rustImports.filter { $0.module == inline }
    }

    /// A call through a path that names no type the reader knows: a module's free function, or a type's callable
    /// when the path ends in a capitalized name.
    func resolveRustPath(_ operand: String, site: CallSite, for caller: Caller) -> Resolved? {
        let segments = operand.components(separatedBy: "::").filter { !$0.isEmpty }
        guard let last = segments.last else { return nil }
        if last.first?.isUppercase == true {
            return resolveType(last, site: site, for: caller)
        }
        let modules = Set(rustModules(segments, from: RustModuleKey(of: caller.entity), uses: rustUses(of: caller)))
        let functions = caller.candidates(named: site.name).filter { callable in
            callable.isFree && callable.rustModule.map(modules.contains) == true
        }
        return pick(functions, for: site, as: .direct)
    }

    /// Whether a path names a module rather than a type: its last segment is lowercase.
    static func isRustModulePath(_ operand: String) -> Bool {
        let last = operand.components(separatedBy: "::").last ?? operand
        return last.first?.isLowercase == true
    }

    /// The modules a path can name from a module: absolute from `crate::`, relative with `self::` and `super::`,
    /// and otherwise a child module, a module or crate a `use` names, a crate of the analyzed files, or a module
    /// from the crate's root.
    func rustModules(_ segments: [String], from module: RustModuleKey, uses: [RustModules.Import]) -> [RustModuleKey] {
        guard let first = segments.first else { return [module] }
        let rest = Array(segments.dropFirst())
        switch first {
        case "crate":
            return [RustModuleKey(crate: module.crate, path: rest)]
        case "self":
            return [RustModuleKey(crate: module.crate, path: module.path + rest)]
        case "super":
            let parents = segments.prefix { $0 == "super" }.count
            guard parents <= module.path.count else { return [] }
            return [RustModuleKey(
                crate: module.crate,
                path: Array(module.path.dropLast(parents)) + segments.dropFirst(parents)
            )]
        default:
            var modules = [
                RustModuleKey(crate: module.crate, path: module.path + segments),
                RustModuleKey(crate: module.crate, path: segments)
            ]
            for imported in uses where imported.local == first && imported.path.first != first {
                modules += rustModules(imported.path + rest, from: module, uses: [])
            }
            for crate in caller(crateNamed: first) where crate != module.crate {
                modules.append(RustModuleKey(crate: crate, path: rest))
            }
            return modules
        }
    }

    private func caller(crateNamed name: String) -> Set<String> {
        base.rustCrates[name, default: []].union(target.rustCrates[name, default: []])
    }
}
