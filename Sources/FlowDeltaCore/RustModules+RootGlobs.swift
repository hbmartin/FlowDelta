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

    /// What a read at the roots of Rust 2015 crates finds: the modules that it names however the configuration
    /// predicates go, those that it names only where an item of the type namespace that a predicate may remove is not
    /// there to shadow them, and whether a way to the name that no such item shadows reads something that no analyzed
    /// file declares.
    struct RootAnswer: Hashable {
        /// The modules that the read names however the predicates go.
        var modules: Set<Module> = []
        /// The modules that an item that a predicate may remove shadows where it is there.
        var shadowable: Set<Module> = []
        /// Whether a way to the name that no such item shadows reads a module that no analyzed file is or declares,
        /// such as one of an external crate, or a `use` of the name that names nothing known, either of which may
        /// bring in a module of the name that the analyzed files do not.
        var readsUnanalyzed = false

        /// Whether the name may name a module that no analyzed file declares: where an item that a predicate may
        /// remove shadows a module of `shadowable` that `modules` lacks, the name is left to the other ways to it, and
        /// one of them reads beyond the analyzed files. Such an answer names no module, which a caller must not read
        /// as none, which would leave it to look for the name elsewhere. Where the other ways read only analyzed
        /// files, the name names the modules of both sets, as where the item is there and the name is left to
        /// nothing, a use of it does not compile.
        var isPossiblyShadowed: Bool {
            readsUnanalyzed && !shadowable.isSubset(of: modules)
        }

        /// The modules that the name names, where it is not possibly shadowed.
        var reached: Set<Module> {
            modules.union(shadowable)
        }

        mutating func formUnion(_ other: RootAnswer) {
            modules.formUnion(other.modules)
            shadowable.formUnion(other.shadowable)
            readsUnanalyzed = readsUnanalyzed || other.readsUnanalyzed
        }
    }

    /// What one query reads at the roots of Rust 2015 crates.
    ///
    /// Each read starts in an order, and a read that `settle(_:_:)` reads keeps the earliest order of a read in
    /// progress that it read through, as Tarjan's algorithm keeps a lowlink. A read whose earliest one started inside
    /// it ends a group of reads that depend on each other, and the reads of the group settle together. A read that
    /// skipped a read in progress is kept only while that read is (`scope(_:)`).
    final class RootReading {
        /// The reads in progress, which a path read on the way does not start again, so a chain of them ends, with
        /// the order each started in.
        var active: [RootRead: Int] = [:]
        /// The modules that each glob of a root reads, by the root, as far as they are known.
        var globSources: [Module: [LocatedUse<Glob>: Set<Module>]] = [:]
        /// The roots whose globs are still being read (`Index.rootGlobSources(at:reading:)`), with the order of the
        /// read of the glob whose path is being read, while which what the root's globs bring in stays as it is.
        var settling: [Module: Int] = [:]
        /// The roots of `settling` whose globs a path read in the current round.
        var consulted: Set<Module> = []
        /// The answers of the reads that settled, which the query gives again rather than reading them again.
        var settled: [SettledRead: RootAnswer] = [:]
        /// How many reads have started, which orders them.
        private var started = 0
        /// The reads that `settle(_:_:)` is reading, innermost last.
        private var frames: [RootReadFrame] = []
        /// The answers of the reads that ended inside a group still being read or while a read that they skipped is
        /// in progress, which the reads after them take rather than reading them again.
        private var provisional: [SettledRead: ProvisionalAnswer] = [:]
        /// The reads of `provisional`, in the order they ended, so the reads of a group are those after the ones that
        /// ended before its first read started.
        private var ended: [SettledRead] = []
        /// What the reads of the groups being read found in their previous rounds.
        private var previous: [SettledRead: RootAnswer] = [:]

        /// Starts a read, and returns the order it starts in.
        func start() -> Int {
            started += 1
            return started
        }

        /// Whether `read` is in progress, which cuts short the read that would start it again, so that it reads on
        /// without it. What that read finds then depends on `read` being in progress, and is kept only while it is.
        func inProgress(_ read: RootRead) -> Bool {
            guard let order = active[read] else { return false }
            skip(order)
            return true
        }

        /// What `read`, while it is in progress, found in the previous round of its group (`settle(_:_:)`), or
        /// nothing in the first round, which the read that would start it again takes instead; nil where it is not in
        /// progress. `answer` is the read whose answer settles for `read`.
        func inProgress(_ read: RootRead, settledAs answer: SettledRead) -> RootAnswer? {
            guard let order = active[read] else { return nil }
            readThrough(order)
            return previous[answer] ?? RootAnswer()
        }

        /// Records that the read being read skipped the read in progress that started in `order`.
        func skip(_ order: Int) {
            guard let top = frames.indices.last else { return }
            frames[top].pinned = min(frames[top].pinned, order)
        }

        /// Records that the read being read took the answer of a read of the group that started in `order`.
        private func readThrough(_ order: Int) {
            guard let top = frames.indices.last else { return }
            frames[top].low = min(frames[top].low, order)
        }

        /// The answer to `read`, as it settled or else as `answer` reads it.
        ///
        /// An answer that reads through no read in progress that started before it is the same wherever the query
        /// reads it, so it settles, and the query gives it again rather than reading it again. One that took the
        /// answer of a read in progress that started before it is part of that read's group: it is kept for the other
        /// reads of the group until the group settles. The first read of a group reads it again, each read of the
        /// group taking what the others found in the round before, until a round finds what the one before did, and
        /// then the whole group settles, so a later read takes each of its answers rather than reading the cycle
        /// again. The rounds stop after one more than there are reads in the group even where they still change, so
        /// a group ends however its reads depend on each other. An answer read while a read in progress before it was
        /// skipped (`inProgress(_:)`) depends on that being in progress, so it and the rest of its group are kept
        /// only while it is (`scope(_:)`) rather than settled.
        func settle(_ read: SettledRead, _ answer: () -> RootAnswer) -> RootAnswer {
            if let known = settled[read] {
                return known
            }
            if let kept = provisional[read] {
                readThrough(kept.low)
                skip(kept.pinned)
                return kept.found
            }
            let order = start()
            let first = ended.count
            var last: [SettledRead: RootAnswer] = [:]
            var approximated: Set<SettledRead> = []
            var rounds = 0
            defer {
                for member in approximated {
                    previous[member] = nil
                }
            }
            while true {
                rounds += 1
                frames.append(RootReadFrame(order: order))
                let found = answer()
                let frame = frames.removeLast()
                if let parent = frames.indices.last {
                    if frame.low < order {
                        frames[parent].low = min(frames[parent].low, frame.low)
                    }
                    if frame.pinned < order {
                        frames[parent].pinned = min(frames[parent].pinned, frame.pinned)
                    }
                }
                if frame.low < order {
                    keep(read, found, low: frame.low, pinned: frame.pinned)
                    return found
                }
                var group = [read: found]
                for member in ended[first...] {
                    group[member] = provisional[member]?.found
                }
                forget(from: first)
                if frame.low == Int.max || group == last || rounds > group.count {
                    if frame.pinned < order {
                        for (member, answer) in group {
                            keep(member, answer, low: Int.max, pinned: frame.pinned)
                        }
                    } else {
                        settled.merge(group) { $1 }
                    }
                    return found
                }
                previous.merge(group) { $1 }
                approximated.formUnion(group.keys)
                last = group
            }
        }

        /// Reads `body` for a read in progress that the reads inside it may skip, and drops what they kept once it
        /// ends, as what depends on its being in progress may then be read otherwise.
        func scope<Result>(_ body: () -> Result) -> Result {
            let mark = ended.count
            defer { forget(from: mark) }
            return body()
        }

        /// Keeps the answer of a read for the reads after it, with the earliest orders of the reads in progress that
        /// it read through and skipped.
        private func keep(_ read: SettledRead, _ found: RootAnswer, low: Int, pinned: Int) {
            provisional[read] = ProvisionalAnswer(found: found, low: low, pinned: pinned)
            ended.append(read)
        }

        /// Drops the answers kept for the reads that ended since the first `count` of them.
        private func forget(from count: Int) {
            for member in ended[count...] {
                provisional[member] = nil
            }
            ended.removeSubrange(count...)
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
    /// the name of a module to the globs. Where an item of the type namespace that a configuration predicate may
    /// remove may shadow a module that the globs bring in, and another way to the name reads beyond the analyzed files
    /// (`RootAnswer.isPossiblyShadowed`), it names no module, as where the item is there the name may name a module
    /// that no analyzed file declares. Where none applies, it is the path from the root when no analyzed crate has the
    /// name, and nil where it names that crate. A read that `reading` has in progress is not started again.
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
        if bindings.contains(where: { $0.local == head }), !reading.inProgress(binding),
           let bound = boundModules(path, at: root, through: binding, bindings: bindings, reading: reading)
        {
            return bound
        }
        let globbed = rootGlobModules(named: head, at: root, reading: reading)
        if globbed.isPossiblyShadowed {
            return []
        }
        if !globbed.reached.isEmpty {
            return Set(globbed.reached.map { RustModules.Module(crate: $0.crate, path: $0.path + path.dropFirst()) })
        }
        return external.isEmpty ? [RustModules.Module(crate: root.crate, path: path)] : nil
    }

    /// What the root's own `use` of the path's head (`binding`) expands the path to, read with that binding in
    /// progress, and nil where it leaves the path as it is.
    private func boundModules(
        _ path: [String],
        at root: RustModules.Module,
        through binding: RustModules.RootRead,
        bindings: [RustModules.Import],
        reading: RustModules.RootReading
    ) -> Set<RustModules.Module>? {
        reading.scope {
            reading.active[binding] = reading.start()
            defer { reading.active[binding] = nil }
            guard let expansion = expansion(path, from: root, imports: bindings, absolute: false, reading: reading)
            else { return [] }
            return expansion.expanded ? qualifierModules(expansion, from: root, reading: reading) : nil
        }
    }

    /// The modules named `name` that the root's globs bring in: in each module that a glob reads
    /// (`rootGlobSources(at:reading:)`), those that the module exposes to the root under that name
    /// (`globbedModules(named:in:root:reading:)`). A glob whose own path is being resolved is not read for that
    /// path, while the root's other globs are. A name that the globs are being read for reads, on the way, what they
    /// brought in under it in the previous round of its group, and nothing in the first, so a cycle of re-exports ends
    /// (`RootReading.inProgress(_:settledAs:)`). The answer settles for the query (`RootReading.settle(_:_:)`), so a
    /// chain of aliases that several globs re-export reads each alias once, rather than once for each way to it, and
    /// so do the aliases of a cycle once the read that started it ends. A module that one glob brings in only where an
    /// item that a configuration predicate may remove is not there stays shadowable whatever the other globs bring in
    /// (`RootAnswer`), and a glob that reads no module or one that no analyzed file is or declares, such as one of an
    /// external crate, reads beyond the analyzed files.
    private func rootGlobModules(
        named name: String,
        at root: RustModules.Module,
        reading: RustModules.RootReading
    ) -> RustModules.RootAnswer {
        let read = RustModules.RootRead.globbed(.init(crate: root.crate, path: [name]))
        let settled = RustModules.SettledRead.globbed(name: name, root: root)
        if let found = reading.inProgress(read, settledAs: settled) {
            return found
        }
        return reading.settle(settled) {
            let globs = rootGlobSources(at: root, reading: reading)
            if let order = reading.settling[root] {
                reading.consulted.insert(root)
                reading.skip(order)
            }
            reading.active[read] = reading.start()
            defer { reading.active[read] = nil }
            var found = RustModules.RootAnswer()
            for (located, sources) in globs where !reading.inProgress(.glob(root, located)) {
                if sources.isEmpty || !sources.allSatisfy(isAnalyzed) {
                    found.readsUnanalyzed = true
                }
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
    /// rounds stop after one more than there are globs, so a cycle of them ends too. A read on the way that takes
    /// what the root's globs bring in so far is kept only while the path of the glob that it was read for is read
    /// (`RootReading.scope(_:)`), so each alias is read once for that path, however many ways lead to it. What the
    /// globs read does not depend on the path that first needs it, so they are read with the reads in progress set
    /// aside, and only once a query.
    private func rootGlobSources(
        at root: RustModules.Module,
        reading: RustModules.RootReading
    ) -> [RustModules.LocatedUse<RustModules.Glob>: Set<RustModules.Module>] {
        if let known = reading.globSources[root] {
            return known
        }
        let globs = moduleGlobs[root, default: []].sorted { String(describing: $0) < String(describing: $1) }
        reading.globSources[root] = [:]
        let outer = reading.active
        defer {
            reading.active = outer
            reading.settling[root] = nil
        }
        var rounds = 0
        var unsettled = true
        while unsettled, rounds <= globs.count {
            rounds += 1
            reading.consulted.remove(root)
            var changed = false
            for located in globs {
                let order = reading.start()
                reading.active = [.glob(root, located): order]
                reading.settling[root] = order
                let bindings = moduleImports[root, default: []].filter { $0.file == located.file }.map(\.entry)
                let sources = reading.scope {
                    qualifierModules(
                        located.entry.path,
                        from: root,
                        imports: bindings,
                        absolute: located.entry.absolute,
                        reading: reading
                    )
                }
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
    /// its visibility, and names no module. Otherwise its own `use` declarations of the name that may bind a type or a
    /// module decide, and those that reach the root count for the modules they name; where it has none, as where each
    /// binds only a value (`importedType(_:in:reading:)`), its globs that reach the root are read for the name in
    /// turn. An item of the type namespace that a configuration predicate may remove, which `source` declares or a
    /// `use` of it binds beside a value, shadows what its globs bring in only where the item is there, so the modules
    /// that they bring in, and those that the globs of the modules that they read bring in, are shadowable
    /// (`RootAnswer`) unless a way to them that no such item shadows reaches them too. Where the item is there, the
    /// name is left to the root's other globs, one of which may read a module that no analyzed file declares, such as
    /// one of an external crate. The answer settles for the query (`RootReading.settle(_:_:)`).
    private func globbedModules(
        named name: String, in source: RustModules.Module, root: RustModules.Module, reading: RustModules.RootReading
    ) -> RustModules.RootAnswer {
        reading.settle(.exposed(name: name, source: source, root: root)) {
            exposedModules(named: name, in: source, root: root, reading: reading)
        }
    }

    /// `globbedModules(named:in:root:reading:)`, read rather than settled. The modules that no item that a predicate
    /// may remove shadows are read first, so that one that a way without such an item reaches counts as there
    /// whatever the predicates. On those ways, a glob that reads no module or one that no analyzed file is or
    /// declares, and a `use` of the name that reaches the root and names something that no analyzed file declares,
    /// read beyond the analyzed files (`RootAnswer.readsUnanalyzed`).
    private func exposedModules(
        named name: String, in source: RustModules.Module, root: RustModules.Module, reading: RustModules.RootReading
    ) -> RustModules.RootAnswer {
        var found = RustModules.RootAnswer()
        var pending = [source]
        var shadowable: [RustModules.Module] = []
        var visited: Set<RustModules.Module> = [root]
        while !pending.isEmpty || !shadowable.isEmpty {
            let shadowed = pending.isEmpty
            let module = shadowed ? shadowable.removeLast() : pending.removeLast()
            guard visited.insert(module).inserted else { continue }
            func record(_ modules: Set<RustModules.Module>) {
                if shadowed {
                    found.shadowable.formUnion(modules)
                } else {
                    found.modules.formUnion(modules)
                }
            }
            let child = RustModules.Module(crate: module.crate, path: module.path + [name])
            if declaresModule(child) {
                if moduleVisibilities[child]?.contains(where: { $0.allows(root, from: module) }) ?? true {
                    record([child])
                }
                continue
            }
            guard !unconditionalTypePaths.contains(child) else { continue }
            func targets(_ path: [String], file: String, absolute: Bool) -> Set<RustModules.Module> {
                useTargets(path, absolute: absolute, file: file, in: module, reading: reading)
            }
            var imported = ImportedType.absent
            for located in moduleImports[module, default: []]
                where located.entry.local == name && imported != .possible
            {
                imported = max(imported, importedType(located, in: module, reading: reading))
            }
            if imported == .possible {
                for located in exports[module, default: []] where located.entry.local == name
                    && located.entry.visibility?.allows(root, from: module) == true
                {
                    let named = targets(located.entry.path, file: located.file, absolute: located.entry.absolute)
                    record(named.filter(declaresModule))
                    if !shadowed, named.isEmpty || !named.allSatisfy(namesKnownItem) {
                        found.readsUnanalyzed = true
                    }
                }
                continue
            }
            let shadows = shadowed || typePaths.contains(child) || imported == .conditional
            for located in traitExportGlobs[module, default: []]
                where located.entry.visibility?.allows(root, from: module) == true
            {
                let read = targets(located.entry.path, file: located.file, absolute: located.entry.absolute)
                if shadows {
                    shadowable.append(contentsOf: read)
                } else {
                    pending.append(contentsOf: read)
                    if read.isEmpty || !read.allSatisfy(isAnalyzed) {
                        found.readsUnanalyzed = true
                    }
                }
            }
        }
        return found
    }

    /// Whether an analyzed file is the module or declares it, so that what it brings in is known.
    private func isAnalyzed(_ module: RustModules.Module) -> Bool {
        declaresModule(module) || inferredModules.contains(module)
    }

    /// Whether an analyzed file declares the item that a `use` path names: a module, or an item of the type or the
    /// value namespace.
    private func namesKnownItem(_ item: RustModules.Module) -> Bool {
        isAnalyzed(item) || typePaths.contains(item) || valuePaths.contains(item) || valueBindings[item] != nil
    }

    /// What a `use` declaration of the module binds in the type namespace, which shadows what the module's globs bring
    /// in. It binds nothing there, and so leaves the type namespace to the globs, where the modules that its path's
    /// qualifier names each declare a function, a constant or a static of its last name, and nothing of that name in
    /// the type namespace that is there wherever the module is (`Index.indexUnconditionalTypePaths(_:declarations:)`),
    /// and neither import that name nor have a glob that could bring a type of it in. Where one of them also declares
    /// an item of the type namespace of that name that a configuration predicate may remove, it binds that item only
    /// where the item is there, so it shadows the module's globs only then. A path of one segment, or one whose
    /// qualifier names no analyzed module, may bind a type or a module.
    private func importedType(
        _ located: RustModules.LocatedUse<RustModules.Import>,
        in module: RustModules.Module,
        reading: RustModules.RootReading
    ) -> ImportedType {
        let path = located.entry.path
        guard path.count > 1, let last = path.last else { return .possible }
        let owners = useTargets(
            Array(path.dropLast()), absolute: located.entry.absolute, file: located.file, in: module, reading: reading
        )
        guard !owners.isEmpty else { return .possible }
        var imported = ImportedType.absent
        for owner in owners {
            let target = RustModules.Module(crate: owner.crate, path: owner.path + [last])
            guard valueBindings[target] != nil, !unconditionalTypePaths.contains(target), !declaresModule(target),
                  !moduleImports[owner, default: []].contains(where: { $0.entry.local == last }),
                  moduleGlobs[owner, default: []].isEmpty
            else { return .possible }
            if typePaths.contains(target) {
                imported = .conditional
            }
        }
        return imported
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
            return RustModules.RootAnswer(
                modules: qualifierModules(path, from: module, imports: bindings, absolute: rooted, reading: reading)
            )
        }.modules
    }
}

/// A read that `RustModules.RootReading.settle(_:_:)` is reading: the order it started in, the earliest order of a read
/// in progress whose answer it took from the previous round of that read's group
/// (`RustModules.RootReading.inProgress(_:settledAs:)`) or from a read of that group that ended, and the earliest order
/// of a read in progress that it skipped (`RustModules.RootReading.inProgress(_:)`).
private struct RootReadFrame {
    let order: Int
    var low = Int.max
    var pinned = Int.max
}

/// What a `use` declaration that a module of a root glob's chain reads binds in the type namespace
/// (`RustModules.Index.importedType(_:in:reading:)`), each case shadowing at least what the one before it does, so the
/// greatest of a module's `use` declarations of a name decides.
private enum ImportedType: Comparable {
    /// Nothing: it binds only a value, and leaves the type namespace to the module's globs.
    case absent
    /// Beside a value, an item of the type namespace that a configuration predicate may remove, which shadows what
    /// the module's globs bring in only where it is there.
    case conditional
    /// Possibly a type or a module, which shadows what the module's globs bring in.
    case possible
}

/// The answer of a read that ended inside a group of reads still being read or while a read that it skipped is in
/// progress, with the earliest orders of the reads in progress that it read through and skipped.
private struct ProvisionalAnswer {
    let found: RustModules.RootAnswer
    let low: Int
    let pinned: Int
}
