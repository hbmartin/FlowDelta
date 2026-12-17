extension RustModules {
    /// The visibility of a `mod` item, by the module's path in its file.
    struct ModuleVisibility: Codable, Hashable, Sendable {
        let path: [String]
        let visibility: UseVisibility
    }

    /// A read that a Rust 2015 path that starts with `::` starts at its crate's root (`Index.qualifierModules`): of
    /// the root's `use` bindings of one name, or of what its globs bring in under one name, each keyed by that name's
    /// path from the root, or of the path of one of the root's globs, keyed by the root and the glob.
    enum RootRead: Hashable {
        case binding(Module)
        case globbed(Module)
        case glob(Module, LocatedUse<Glob>)
    }

    /// A read whose answer one query keeps once it is settled: what the globs of a root bring in under one name, what
    /// one module that a glob of the root reads exposes to the root under one name, or what the path of a `use`
    /// declaration or glob of a module names, keyed by the path and the file and module it is written in.
    enum SettledRead: Hashable {
        case globbed(name: String, root: Module)
        case exposed(name: String, source: Module, root: Module)
        case path([String], absolute: Bool, file: String, module: Module)
    }

    /// What one query reads at the roots of Rust 2015 crates.
    final class RootReading {
        /// The reads in progress, which a path read on the way does not start again, so a chain of them ends.
        var active: Set<RootRead> = []
        /// The modules that each glob of a root reads, by the root, as far as they are known.
        var globSources: [Module: [LocatedUse<Glob>: Set<Module>]] = [:]
        /// The roots whose globs are still being read (`Index.rootGlobSources(at:reading:)`).
        var settling: Set<Module> = []
        /// The roots of `settling` whose globs a path read in the current round.
        var consulted: Set<Module> = []
        /// The answers of the reads that settled, which the query gives again rather than reading them again.
        var settled: [SettledRead: Set<Module>] = [:]
        /// How many reads were cut short so far: reads in progress that were not started again, and reads of the globs
        /// of a root while those were still being read.
        var cuts = 0

        /// Whether `read` is in progress, which cuts short the read that would start it again.
        func inProgress(_ read: RootRead) -> Bool {
            guard active.contains(read) else { return false }
            cuts += 1
            return true
        }

        /// The answer to `read`, as it settled or else as `answer` reads it. The answer settles where nothing was cut
        /// short while it was read: it then depends on no read in progress, so it is the same wherever the query
        /// reads it again, and the query gives it again rather than reading it again. An answer read through a read
        /// in progress may lack what that read finds, so it is read again where it is needed.
        func settle(_ read: SettledRead, _ answer: () -> Set<Module>) -> Set<Module> {
            if let known = settled[read] {
                return known
            }
            let start = cuts
            let found = answer()
            if cuts == start {
                settled[read] = found
            }
            return found
        }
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

    /// The items of the type namespace that are there wherever their module is: those that each body of the module,
    /// a file that is the module or an inline `mod` item of it, declares with no `#[cfg]` or `#[cfg_attr]` of their
    /// own. A predicate on the `mod` item or file around such an item removes the module with it, but one on the item
    /// itself, or alternate bodies under distinct predicates of which only some declare it, leave the module without
    /// the item where the predicate fails. A file whose encoding does not say which of its items have a predicate
    /// declares none of them so.
    static func indexUnconditionalTypePaths(
        _ resolved: [String: Set<RustModules.Module>], declarations: [String: RustModules.ModuleDeclarations]
    ) -> Set<RustModules.Module> {
        var bodies: [RustModules.Module: Int] = [:]
        var declared: [RustModules.Module: Int] = [:]
        for (file, owners) in resolved {
            guard let facts = declarations[file] else { continue }
            var inline: [[String]: Int] = [[]: 1]
            for path in facts.declared {
                inline[path, default: 0] += 1
            }
            for path in facts.external {
                inline[path, default: 0] -= 1
            }
            var types: [[String]: Int] = [:]
            if let conditional = facts.conditionalTypePaths {
                for path in facts.typePaths ?? [] {
                    types[path, default: 0] += 1
                }
                for path in conditional {
                    types[path, default: 0] -= 1
                }
            }
            for owner in owners {
                for (path, count) in inline where count > 0 {
                    bodies[.init(crate: owner.crate, path: owner.path + path), default: 0] += count
                }
                for (path, count) in types where count > 0 {
                    declared[.init(crate: owner.crate, path: owner.path + path), default: 0] += count
                }
            }
        }
        return Set(declared.compactMap { type, count in
            let module = RustModules.Module(crate: type.crate, path: Array(type.path.dropLast()))
            return count >= bodies[module, default: Int.max] ? type : nil
        })
    }

    /// What a 2015 path that starts with `::` names at the crate root: the root's module of its first segment, or
    /// the path that the root's own `use` of that name expands to, or else a module of that name that a glob of the
    /// root brings in, as a `use` named like its own head that names no module (`use ::x::x;` for a function) leaves
    /// the name of a module to the globs. Where none applies, it is the path from the root when no analyzed crate has
    /// the name, and nil where it names that crate. A read that `reading` has in progress is not started again.
    func rootModules(
        _ path: [String], at root: RustModules.Module, reading: RustModules.RootReading, external: Set<String>
    ) -> Set<RustModules.Module>? {
        guard let first = path.first else { return nil }
        if declaresModule(.init(crate: root.crate, path: [first])) {
            return [RustModules.Module(crate: root.crate, path: path)]
        }
        let head = RustModules.typeStem(first)
        let binding = RustModules.RootRead.binding(.init(crate: root.crate, path: [head]))
        let bindings = moduleImports[root, default: []].map(\.entry)
        if bindings.contains(where: { $0.local == head }), !reading.inProgress(binding) {
            reading.active.insert(binding)
            defer { reading.active.remove(binding) }
            guard let expansion = expansion(path, from: root, imports: bindings, absolute: false, reading: reading)
            else { return [] }
            if expansion.expanded {
                return qualifierModules(expansion, from: root, reading: reading)
            }
        }
        let globbed = rootGlobModules(named: head, at: root, reading: reading)
        if !globbed.isEmpty {
            return Set(globbed.map { RustModules.Module(crate: $0.crate, path: $0.path + path.dropFirst()) })
        }
        return external.isEmpty ? [RustModules.Module(crate: root.crate, path: path)] : nil
    }

    /// The modules named `name` that the root's globs bring in: in each module that a glob reads
    /// (`rootGlobSources(at:reading:)`), those that the module exposes to the root under that name
    /// (`globbedModules(named:in:root:reading:)`). A glob whose own path is being resolved is not read for that
    /// path, while the root's other globs are, and the globs are not read for a name while they are being read for it.
    /// The answer settles for the query (`RootReading.settle(_:_:)`), so a chain of aliases that several globs
    /// re-export reads each alias once, rather than once for each way to it.
    private func rootGlobModules(
        named name: String,
        at root: RustModules.Module,
        reading: RustModules.RootReading
    ) -> Set<RustModules.Module> {
        let read = RustModules.RootRead.globbed(.init(crate: root.crate, path: [name]))
        guard !reading.inProgress(read) else { return [] }
        return reading.settle(.globbed(name: name, root: root)) {
            let globs = rootGlobSources(at: root, reading: reading)
            if reading.settling.contains(root) {
                reading.consulted.insert(root)
                reading.cuts += 1
            }
            reading.active.insert(read)
            defer { reading.active.remove(read) }
            var found: Set<RustModules.Module> = []
            for (located, sources) in globs where !reading.inProgress(.glob(root, located)) {
                for source in sources {
                    found.formUnion(globbedModules(named: name, in: source, root: root, reading: reading))
                }
            }
            return found
        }
    }

    /// The modules that each of the root's globs reads. A glob's path is resolved with the root's imports of its file
    /// and, where it starts with `::`, with what the root's other globs bring in so far, so one glob can read a module
    /// that another brings in, whatever their order. The globs are read in rounds, from none known, until a round
    /// changes none that a path read during it. A chain of globs so settles in one more round than its length, and the
    /// rounds stop after one more than there are globs, so a cycle of them ends too. What the globs read does not
    /// depend on the path that first needs it, so they are read with the reads in progress set aside, and only once a
    /// query.
    private func rootGlobSources(
        at root: RustModules.Module,
        reading: RustModules.RootReading
    ) -> [RustModules.LocatedUse<RustModules.Glob>: Set<RustModules.Module>] {
        if let known = reading.globSources[root] {
            return known
        }
        let globs = moduleGlobs[root, default: []].sorted { String(describing: $0) < String(describing: $1) }
        reading.globSources[root] = [:]
        reading.settling.insert(root)
        let outer = reading.active
        defer {
            reading.active = outer
            reading.settling.remove(root)
        }
        var rounds = 0
        var unsettled = true
        while unsettled, rounds <= globs.count {
            rounds += 1
            reading.consulted.remove(root)
            var changed = false
            for located in globs {
                reading.active = [.glob(root, located)]
                let bindings = moduleImports[root, default: []].filter { $0.file == located.file }.map(\.entry)
                let sources = qualifierModules(
                    located.entry.path,
                    from: root,
                    imports: bindings,
                    absolute: located.entry.absolute,
                    reading: reading
                )
                if reading.globSources[root]?[located] ?? [] != sources {
                    changed = true
                }
                reading.globSources[root, default: [:]][located] = sources
            }
            unsettled = changed && reading.consulted.contains(root)
        }
        return reading.globSources[root] ?? [:]
    }

    /// The modules named `name` that a glob of the root reads in `source`, which are only those that `source` exposes
    /// to the root, as a glob imports only the names visible where it is written. A module shares the type namespace
    /// with structs, enums, unions, traits and type aliases, and in it what `source` declares or imports shadows what
    /// its globs bring in. A module that `source` declares counts where its visibility reaches the root, and also
    /// where no visibility is recorded for it at all, as in earlier encodings, which so read as they did before
    /// visibilities were recorded. Any other item of the type namespace that `source` declares under the name, and
    /// that is there wherever `source` is (`Index.indexUnconditionalTypePaths(_:declarations:)`), shadows, whatever
    /// its visibility, and names no module. One that a configuration predicate may remove does not, as whether it is
    /// there is unknown, and the name reads as where it is not. Otherwise its own `use` declarations of the name that
    /// may bind a type or a module decide, and those that reach the root count for the modules they name; where it
    /// has none, as where each binds only a value (`bindsOnlyValue(_:in:reading:)`), its globs that reach the root are
    /// read for the name in turn. The answer settles for the query (`RootReading.settle(_:_:)`).
    private func globbedModules(
        named name: String, in source: RustModules.Module, root: RustModules.Module, reading: RustModules.RootReading
    ) -> Set<RustModules.Module> {
        reading.settle(.exposed(name: name, source: source, root: root)) {
            exposedModules(named: name, in: source, root: root, reading: reading)
        }
    }

    /// `globbedModules(named:in:root:reading:)`, read rather than settled.
    private func exposedModules(
        named name: String, in source: RustModules.Module, root: RustModules.Module, reading: RustModules.RootReading
    ) -> Set<RustModules.Module> {
        var found: Set<RustModules.Module> = []
        var pending = [source]
        var visited: Set<RustModules.Module> = [root]
        while let module = pending.popLast() {
            guard visited.insert(module).inserted else { continue }
            let child = RustModules.Module(crate: module.crate, path: module.path + [name])
            if declaresModule(child) {
                if moduleVisibilities[child]?.contains(where: { $0.allows(root, from: module) }) ?? true {
                    found.insert(child)
                }
                continue
            }
            guard !unconditionalTypePaths.contains(child) else { continue }
            func targets(_ path: [String], file: String, absolute: Bool) -> Set<RustModules.Module> {
                useTargets(path, absolute: absolute, file: file, in: module, reading: reading)
            }
            let uses = moduleImports[module, default: []].filter { $0.entry.local == name }
            if uses.contains(where: { !bindsOnlyValue($0, in: module, reading: reading) }) {
                for located in exports[module, default: []] where located.entry.local == name
                    && located.entry.visibility?.allows(root, from: module) == true
                {
                    let named = targets(located.entry.path, file: located.file, absolute: located.entry.absolute)
                    found.formUnion(named.filter(declaresModule))
                }
                continue
            }
            for located in traitExportGlobs[module, default: []]
                where located.entry.visibility?.allows(root, from: module) == true
            {
                pending.append(contentsOf: targets(
                    located.entry.path, file: located.file, absolute: located.entry.absolute
                ))
            }
        }
        return found
    }

    /// Whether a `use` declaration of the module binds only a value, and so leaves the type namespace to the module's
    /// globs: where the modules that its path's qualifier names each declare a function, a constant or a static of its
    /// last name, and nothing of that name in the type namespace, and neither import that name nor have a glob that
    /// could bring a type of it in. A path of one segment, or one whose qualifier names no analyzed module, may bind a
    /// type or a module.
    private func bindsOnlyValue(
        _ located: RustModules.LocatedUse<RustModules.Import>,
        in module: RustModules.Module,
        reading: RustModules.RootReading
    ) -> Bool {
        let path = located.entry.path
        guard path.count > 1, let last = path.last else { return false }
        let owners = useTargets(
            Array(path.dropLast()), absolute: located.entry.absolute, file: located.file, in: module, reading: reading
        )
        return !owners.isEmpty && owners.allSatisfy { owner in
            let target = RustModules.Module(crate: owner.crate, path: owner.path + [last])
            return valueBindings[target] != nil && !typePaths.contains(target) && !declaresModule(target)
                && !moduleImports[owner, default: []].contains { $0.entry.local == last }
                && moduleGlobs[owner, default: []].isEmpty
        }
    }

    /// The modules that the path of a `use` declaration or glob of the module names, read with the module's imports
    /// of the file that it is written in. In Rust 2015 a `use` path that starts with no `crate`, `self` or `super`
    /// starts at the crate root, as one that starts with `::` does, so `use values::x;` in `left` names the root's
    /// `values::x` even where `left` has a `values` of its own; from 2018 on it starts in the module. The answer
    /// settles for the query (`RootReading.settle(_:_:)`), as each name that a root glob is read for reads the paths
    /// of the same declarations again.
    private func useTargets(
        _ path: [String],
        absolute: Bool,
        file: String,
        in module: RustModules.Module,
        reading: RustModules.RootReading
    ) -> Set<RustModules.Module> {
        let rooted = absolute || absolutePathRoot(of: module) != nil
            && path.first.map { !["crate", "self", "super"].contains($0) } == true
        return reading.settle(.path(path, absolute: rooted, file: file, module: module)) {
            let bindings = moduleImports[module, default: []].filter { $0.file == file }.map(\.entry)
            return qualifierModules(path, from: module, imports: bindings, absolute: rooted, reading: reading)
        }
    }
}
