extension RustModules {
    /// The visibility of a `mod` item, by the module's path in its file.
    struct ModuleVisibility: Codable, Hashable, Sendable {
        let path: [String]
        let visibility: UseVisibility
    }
}

extension RustModules.Index {
    /// The visibilities of each module that a `mod` item declares, by the module's path in each module that its file
    /// is.
    static func indexModuleVisibilities(
        _ resolved: [String: Set<RustModules.Module>], declarations: [String: RustModules.ModuleDeclarations]
    ) -> [RustModules.Module: Set<RustModules.UseVisibility>] {
        var visibilities: [RustModules.Module: Set<RustModules.UseVisibility>] = [:]
        for (file, owners) in resolved {
            for declared in declarations[file]?.moduleVisibilities ?? [] {
                for owner in owners {
                    let module = RustModules.Module(crate: owner.crate, path: owner.path + declared.path)
                    visibilities[module, default: []].insert(declared.visibility)
                }
            }
        }
        return visibilities
    }
}
