extension MemberTypeNames {
    /// The modules that the first segment of a path that starts with `::` names. In Rust 2015 such a path begins at
    /// the crate root, so the segment is the root's child of that name, as after `crate::`, and an external crate
    /// only where the root has no such child, as an `extern crate` at the root binds the crate's name there. From
    /// 2018 on the segment is always an external crate, as it is in every edition where an `extern crate` item makes
    /// the path (`externCrate`).
    func rustAbsoluteRoots(
        _ first: String, in module: RustModules.Module, externCrate: Bool = false, visiting: Set<RustVisit>
    ) -> Set<RustModules.Module> {
        guard let index = rustIndex else { return [] }
        if !externCrate, let root = index.absolutePathRoot(of: module) {
            let local = rustChild(first, of: root, reader: module, visiting: visiting)
            if !local.isEmpty {
                return local
            }
        }
        let crates = index.externalCrates[RustModules.typeStem(first), default: []].subtracting([module.crate])
        return Set(crates.map { .init(crate: $0, path: []) })
    }

    /// Whether the root of a path that `RustModules.expandImports` expanded names a crate outside the analyzed ones
    /// rather than a local module or item. A relative path reads its root in the module; one that starts with `::`
    /// reads it at the crate root in Rust 2015, as `rustAbsoluteRoots(_:in:externCrate:visiting:)` does, and names an
    /// external crate from 2018 on, as a root that an `extern crate` binding gives does in every edition.
    func isUnanalyzedRustCrate(_ expanded: RustModules.ExpandedImport, in module: RustModules.Module) -> Bool {
        guard let root = expanded.path.first, rustIndex?.externalCrates[root] == nil else { return false }
        guard !expanded.externCrate, let scope = expanded.absolute ? rustIndex?.absolutePathRoot(of: module) : module
        else { return true }
        return !["crate", "self", "super", "Self"].contains(root) && !hasRustLocalOwner(root, in: scope)
    }
}
