extension RustModules {
    package struct Module: Hashable, Sendable {
        package let crate: String
        package let path: [String]

        package init(crate: String, path: [String]) {
            self.crate = crate
            self.path = path
        }
    }

    /// The layout shared by a crate's root and its conventional modules, before reading `mod` declarations.
    struct Layout {
        let directory: String
        let root: String?
        let module: [String]
        var provisionalRoot = false
    }

    static func layout(of path: String, packageSources: Set<String> = []) -> Layout {
        let parts = path.split(separator: "/").map(String.init)
        guard let file = parts.last else { return Layout(directory: "", root: nil, module: []) }
        let directories = Array(parts.dropLast())
        let stem = file.hasSuffix(".rs") ? String(file.dropLast(3)) : file
        let container: Int?
        if let target = targetContainer(in: directories, packageSources: packageSources) {
            container = target
        } else if let source = sourceDirectory(in: directories, packageSources: packageSources) {
            let afterSource = source + 1
            if directories.indices.contains(afterSource), directories[afterSource] == "bin" {
                container = afterSource
            } else {
                let directory = parts[...source].joined(separator: "/")
                let inner = Array(directories.dropFirst(afterSource))
                if inner.isEmpty, stem == "main" || stem == "lib" {
                    return Layout(directory: directory, root: path, module: [])
                }
                return Layout(directory: directory, root: nil, module: stem == "mod" ? inner : inner + [stem])
            }
        } else {
            container = nil
        }
        if let container {
            let inner = Array(directories.dropFirst(container + 1))
            if inner.isEmpty {
                return Layout(directory: path, root: path, module: [], provisionalRoot: true)
            }
            let rootDirectory = parts[...container].joined(separator: "/") + "/" + inner[0]
            let nested = Array(inner.dropFirst())
            if nested.isEmpty, stem == "main" {
                return Layout(directory: rootDirectory, root: rootDirectory, module: [], provisionalRoot: true)
            }
            return Layout(directory: rootDirectory, root: nil, module: stem == "mod" ? nested : nested + [stem])
        }
        return Layout(directory: directories.joined(separator: "/"), root: nil, module: [stem])
    }

    private struct PendingModule {
        let file: ModuleFile
        let module: Module
        let unconditional: Bool
        var ancestors: Set<String> = []
        var route = LoadRoute()
        /// Where the file is one of alternate files of its module, what every one of them loads alike.
        var sharedLoads: SharedLoads?
    }

    /// The modules each file is, those it is wherever the configuration predicates go, and those that every way that
    /// loads it as them goes through a marked `mod` item without a body (`LoadRoute.marked`), as `mod` declarations
    /// reach them, with the alternate files that every way to a file goes through, for the files that no way reaches
    /// without one (`AlternateFiles`).
    private struct FollowedModules {
        var files: [String: Set<Module>] = [:]
        var unconditional: [String: Set<Module>] = [:]
        var markedLoads: [String: Set<Module>] = [:]
        var alternates: [String: AlternateFiles] = [:]
    }

    struct LocatedUse<Entry: Hashable & Sendable>: Hashable, Sendable {
        let file: String
        let entry: Entry
    }

    /// The modules a file belongs to on one revision. A file can be included by more than one root.
    package struct Index: Equatable, Sendable {
        private let files: [String: Set<Module>]
        private let declaredModules: Set<Module>
        let inferredModules: Set<Module>
        let exports: [Module: Set<LocatedUse<Import>>]
        let exportGlobs: [Module: Set<LocatedUse<Glob>>]
        let anonymousExports: [Module: Set<LocatedUse<Import>>]
        let traitExportGlobs: [Module: Set<LocatedUse<Glob>>]
        /// Every module-level `use` and glob by the module it binds in, private ones included, which the module's
        /// descendants can also name.
        let moduleImports: [Module: Set<LocatedUse<Import>>]
        let moduleGlobs: [Module: Set<LocatedUse<Glob>>]
        let declarations: [String: ModuleDeclarations]
        let valuePaths: Set<Module>
        let valueBindings: [Module: Set<UseVisibility>]
        /// The visibilities of each module that a `mod` item declares, as its declarations say them.
        let moduleVisibilities: [Module: Set<UseVisibility>]
        let arrayLengths: [Module: Set<LocatedUse<ArrayLengthConstant>>]
        let typePaths: Set<Module>
        /// The items of the type namespace that each body of their module declares with no configuration predicate of
        /// their own (`indexUnconditionalTypePaths(_:declarations:)`).
        let unconditionalTypePaths: Set<Module>
        private let productionTestNamedFiles: Set<String>
        package let externalCrates: [String: Set<String>]
        /// The library crates of each binary, test, example or bench crate's package (`packageLibraries(of:)`).
        let librariesByCrate: [String: Set<String>]
        /// What the crates' and modules' attributes and editions say about their implicit preludes (`prelude(of:)`).
        let preludes: Preludes
        /// The alternate files that the ways to a file go through, for the files that every way reaches through one
        /// (`compatibility(of:with:)`).
        let alternates: [String: AlternateFiles]
        /// Whether the ways to some file of `alternates` go through distinct alternate files.
        let hasInexactAlternates: Bool

        package init(snapshots: [SourceSnapshot]) {
            let sources = Dictionary(snapshots.lazy.filter { $0.language == .rust }.map { ($0.path, $0) }) { first, _ in
                first
            }
            let context = Self.declarationContext(for: sources)
            let declarations = context.modules
            self.declarations = declarations
            let libraryNames = context.libraryNames
            let libraryRoots = context.libraryRoots ?? [:]
            let targets = context.targetPackages ?? [:]
            let packageSources = Self.packageSources(declarations: declarations, libraryNames: libraryNames)
                .union(targets.values).union(libraryRoots.keys)
            let roots = Set(libraryRoots.values).union(targets.keys)
            let layouts = Self.moduleLayouts(declarations.keys, packageSources: packageSources, targets: roots)
            var rootsByDirectory: [String: Set<String>] = [:]
            var declaredByRoot: [String: [[String]]] = [:]
            let pending: [PendingModule] = layouts.keys.sorted(by: >).compactMap { path in
                guard let root = layouts[path]?.root else { return nil }
                let production = !SourcePathRole.isTest(path) && declarations[path]?.conditional != true
                return .init(file: .init(root: path), module: .init(crate: root, path: []), unconditional: production)
            }
            let followed = Self.followDeclarations(
                from: pending, in: declarations, layouts: layouts, unavailable: context.unavailableModulePaths ?? []
            )
            for (path, layout) in layouts {
                if let root = layout.root {
                    guard followed.files[path]?.contains(.init(crate: root, path: [])) == true else { continue }
                    rootsByDirectory[layout.directory, default: []].insert(root)
                    declaredByRoot[root] = declarations[path]?.external ?? []
                }
            }
            productionTestNamedFiles = Self.productionTestNamedFiles(in: followed.unconditional.keys)
            alternates = followed.alternates
            hasInexactAlternates = followed.alternates.values.contains { !$0.exact }
            var resolved = followed.files
            for (path, layout) in layouts where resolved[path] == nil {
                resolved[path] = Self.unreachedModules(
                    of: layout, rootsByDirectory: rootsByDirectory, declaredByRoot: declaredByRoot
                )
            }
            declaredModules = Set(resolved.flatMap { path, modules in
                modules.flatMap { module in
                    (declarations[path]?.declared ?? []).map {
                        Module(crate: module.crate, path: module.path + $0)
                    }
                }
            })
            inferredModules = Set(resolved.values.joined()).subtracting(declaredModules)
            valuePaths = Self.indexPaths(resolved, declarations: declarations, entries: \.valuePaths)
            valueBindings = Self.indexValueBindings(resolved, declarations: declarations)
            moduleVisibilities = Self.indexModuleVisibilities(resolved, declarations: declarations)
            arrayLengths = Self.indexExports(
                resolved, declarations: declarations, entries: \.arrayLengths, inline: \.path
            )
            typePaths = Self.indexPaths(resolved, declarations: declarations, entries: \.typePaths)
            unconditionalTypePaths = Self.indexUnconditionalTypePaths(resolved, declarations: declarations)
            exports = Self.indexExports(resolved, declarations: declarations, entries: \.exports, inline: \.module)
            exportGlobs = Self.indexExports(
                resolved, declarations: declarations, entries: \.exportGlobs, inline: \.module
            )
            anonymousExports = Self.indexExports(
                resolved, declarations: declarations, entries: \.anonymousExports, inline: \.module
            )
            traitExportGlobs = Self.indexExports(
                resolved, declarations: declarations, entries: \.traitGlobsForLookup, inline: \.module
            )
            moduleImports = Self.indexExports(
                resolved, declarations: declarations, entries: \.imports, inline: \.module
            )
            moduleGlobs = Self.indexExports(resolved, declarations: declarations, entries: \.globs, inline: \.module)
            files = resolved
            let crates = Set(resolved.values.joined().map(\.crate))
            let libraries = Self.selectedLibraries(
                among: crates,
                declaredRoots: Set(rootsByDirectory.values.joined()),
                packageSources: packageSources,
                configuredRoots: libraryRoots
            )
            externalCrates = Self.crateNames(
                for: crates, libraries: libraries, context: context, packageSources: packageSources
            )
            librariesByCrate = Self.packageLibraries(
                among: crates, packageSources: packageSources, targetPackages: targets, libraries: libraries
            )
            let editions = Self.editions(of: crates, context: context, sources: packageSources, libraries: libraries)
            preludes = Preludes(
                files: resolved, declarations: declarations, editions: editions, markedLoads: followed.markedLoads
            )
        }

        /// The modules of a file that no changed `mod` tree reaches: those of the roots of its directory that declare
        /// its top module, or of all of them when none does, as a library and a binary share `src/`.
        private static func unreachedModules(
            of layout: Layout, rootsByDirectory: [String: Set<String>], declaredByRoot: [String: [[String]]]
        ) -> Set<Module> {
            let roots = rootsByDirectory[layout.directory, default: []]
            let declaring = roots.filter { root in
                declaredByRoot[root, default: []].contains { layout.module.starts(with: $0) }
            }
            let crates: Set<String> = if !declaring.isEmpty {
                declaring
            } else if roots.count > 1 || roots.first?.hasSuffix("/lib.rs") == true {
                roots
            } else {
                [layout.directory]
            }
            return Set(crates.map { Module(crate: $0, path: layout.module) })
        }

        private static func moduleLayouts(
            _ paths: some Sequence<String>, packageSources: Set<String>, targets: Set<String>
        ) -> [String: Layout] {
            Dictionary(uniqueKeysWithValues: paths.map { path in
                let layout = RustModules.layout(of: path, packageSources: packageSources)
                let target = Layout(directory: layout.directory, root: path, module: [])
                return (path, targets.contains(path) ? target : layout)
            })
        }

        private static func crateNames(
            for crates: Set<String>,
            libraries: [String: String],
            context: RevisionContext,
            packageSources: Set<String>
        ) -> [String: Set<String>] {
            let configuredRoots = context.libraryRoots ?? [:]
            let configured = Set(configuredRoots.values)
            let suppressedDirectories = Set(configuredRoots.compactMap { source, root -> String? in
                let directory = RustModules.layout(of: root, packageSources: packageSources).directory
                guard directory != source, libraries[directory] == nil, context.libraryNames[directory] == nil
                else { return nil }
                return directory
            })
            var named: [String: Set<String>] = [:]
            for crate in crates where !configured.contains(crate) {
                let source = crate.hasSuffix("/lib.rs") ? String(crate.dropLast("/lib.rs".count)) : crate
                guard configuredRoots[source] == nil, !suppressedDirectories.contains(crate),
                      let name = context.libraryNames[source] ?? RustModules.crateName(ofCrate: crate)
                else { continue }
                named[name, default: []].insert(libraries[source] ?? crate)
            }
            for (source, library) in libraries {
                if let name = context.libraryNames[source] ?? RustModules.crateName(ofCrate: source) {
                    named[name, default: []].insert(library)
                }
            }
            return named
        }

        private static func indexValueBindings(
            _ resolved: [String: Set<Module>], declarations: [String: ModuleDeclarations]
        ) -> [Module: Set<UseVisibility>] {
            var bindings: [Module: Set<UseVisibility>] = [:]
            for (file, owners) in resolved {
                guard let facts = declarations[file] else { continue }
                let values = facts.valueBindings ?? (facts.valuePaths ?? []).map {
                    ValueBinding(path: $0, visibility: .unrestricted)
                }
                for owner in owners {
                    for value in values {
                        let key = Module(crate: owner.crate, path: owner.path + value.path)
                        bindings[key, default: []].insert(value.visibility)
                    }
                }
            }
            return bindings
        }

        private static func indexPaths(
            _ modules: [String: Set<Module>],
            declarations: [String: ModuleDeclarations],
            entries: KeyPath<ModuleDeclarations, [[String]]?>
        ) -> Set<Module> {
            Set(modules.flatMap { file, owners in
                owners.flatMap { owner in
                    (declarations[file]?[keyPath: entries] ?? []).map {
                        Module(crate: owner.crate, path: owner.path + $0)
                    }
                }
            })
        }

        private static func indexExports<Entry: Hashable & Sendable>(
            _ modules: [String: Set<Module>],
            declarations: [String: ModuleDeclarations],
            entries: KeyPath<ModuleDeclarations, [Entry]?>,
            inline: KeyPath<Entry, [String]>
        ) -> [Module: Set<LocatedUse<Entry>>] {
            var exports: [Module: Set<LocatedUse<Entry>>] = [:]
            for (file, locations) in modules {
                for entry in declarations[file]?[keyPath: entries] ?? [] {
                    for module in locations {
                        let owner = Module(crate: module.crate, path: module.path + entry[keyPath: inline])
                        exports[owner, default: []].insert(.init(file: file, entry: entry))
                    }
                }
            }
            return exports
        }

        private static func packageSources(
            declarations: [String: ModuleDeclarations], libraryNames: [String: String]
        ) -> Set<String> {
            Set(libraryNames.keys).union(declarations.keys.compactMap { path -> String? in
                if ["src/lib.rs", "src/main.rs"].contains(path) || path.hasSuffix("/src/lib.rs")
                    || path.hasSuffix("/src/main.rs")
                {
                    return MemberImports.directory(of: path)
                }
                return nil
            })
        }

        private static func productionTestNamedFiles(in paths: Dictionary<String, Set<Module>>.Keys) -> Set<String> {
            Set(paths.filter { path in
                let parts = path.split(separator: "/")
                guard SourcePathRole.isTest(path), let source = parts.lastIndex(of: "src") else { return false }
                let withoutTests = parts[...source] + parts.dropFirst(source + 1).filter { $0 != "tests" }
                return !SourcePathRole.isTest(withoutTests.joined(separator: "/"))
            })
        }

        /// Follows `mod` declarations down from the crate roots. An explicit `mod` beats an inferred root, so a
        /// provisional root that another root declares is followed only as that module, whatever the paths' lengths,
        /// unless no remaining root reaches it, as when two roots declare each other.
        private static func followDeclarations(
            from roots: [PendingModule],
            in declarations: [String: ModuleDeclarations],
            layouts: [String: Layout],
            unavailable: [String]
        ) -> FollowedModules {
            let available = Set(declarations.keys).union(unavailable)
            let every = followDeclarations(roots, in: declarations, available: available)
            let rootIndices = Dictionary(uniqueKeysWithValues: roots.indices.map { (roots[$0].module.crate, $0) })
            let claims = roots.map { entry in
                Set(every.files[entry.file.path, default: []].compactMap { module in
                    module.path.isEmpty ? nil : rootIndices[module.crate]
                })
            }
            var selected = Set(roots.indices.filter { layouts[roots[$0].file.path]?.provisionalRoot != true })
            var remaining = Set(roots.indices).subtracting(selected)
            remaining = remaining.filter { claims[$0].isDisjoint(with: selected) }
            while !remaining.isEmpty {
                // A root reached as a module can use different paths from the same file used as a root.
                // Drop only the direct claims of selected roots, and reconsider roots behind a removed claimant.
                let candidates = remaining.sorted()
                let positions = Dictionary(uniqueKeysWithValues: candidates.enumerated()
                    .map { ($0.element, $0.offset) })
                var successors = Array(repeating: [Int](), count: candidates.count)
                for (destination, root) in candidates.enumerated() {
                    for claimant in claims[root] {
                        if let source = positions[claimant] {
                            successors[source].append(destination)
                        }
                    }
                }
                let groups = StackGraph.stronglyConnectedComponents(successors: successors)
                var component = Array(repeating: 0, count: candidates.count)
                for (group, members) in groups.enumerated() {
                    for member in members {
                        component[member] = group
                    }
                }
                var claimedGroups: Set<Int> = []
                for (source, targets) in successors.enumerated() {
                    for target in targets where component[source] != component[target] {
                        claimedGroups.insert(component[target])
                    }
                }
                let selectedNow = Set(groups.indices.filter { !claimedGroups.contains($0) }.flatMap { group in
                    groups[group].map { candidates[$0] }
                })
                selected.formUnion(selectedNow)
                remaining.subtract(selectedNow)
                remaining = remaining.filter { claims[$0].isDisjoint(with: selectedNow) }
            }
            guard selected.count != roots.count else { return every }
            return followDeclarations(
                roots.indices.filter(selected.contains).map { roots[$0] },
                in: declarations,
                available: available
            )
        }

        private static func followDeclarations(
            _ roots: [PendingModule], in declarations: [String: ModuleDeclarations], available: Set<String>
        ) -> FollowedModules {
            var pending = roots
            var followed = FollowedModules()
            var routes: [String: [Module: LoadRoute]] = [:]
            var sharedAncestors: [String: [Module: Set<String>]] = [:]
            var released: [String: [Module: [ChildLoad: LoadRoute]]] = [:]
            while let entry = pending.popLast() {
                let file = entry.file.path
                let module = entry.module
                let always = entry.unconditional
                let reached = followed.files[file, default: []].insert(module).inserted
                let proven = always && followed.unconditional[file, default: []].insert(module).inserted
                // A module keeps only what every way to it says. A way that says less than those before it is followed
                // again, so that the module's children know that too, but each module can only lose what its first way
                // said, so the walk stays short however many ways lead to it.
                let known = routes[file]?[module]
                let route = known.map { $0.common(with: entry.route) } ?? entry.route
                routes[file, default: [:]][module] = route
                // A child that every alternate of the module loads alike (`SharedLoads`) takes, on a way through
                // those alternates, the route of the file that declares them, and on any other way the way's route,
                // and it keeps only what every way says, as the module does.
                let kept = released[file]?[module] ?? [:]
                var freed = kept
                for (load, common) in kept {
                    freed[load] = common.common(with: entry.sharedLoads?.route(of: load) ?? entry.route)
                }
                if let sharing = entry.sharedLoads {
                    for load in sharing.loads where freed[load] == nil {
                        freed[load] = known.map { $0.common(with: sharing.route) } ?? sharing.route
                    }
                }
                released[file, default: [:]][module] = freed
                // A `mod` item that loads a file already loaded on the way to it is a cycle on that way only. So a way
                // without some file that every way before it loaded may reach children, here or further down, that none
                // of those could: it is followed again, with the files that it loaded itself, and each module can lose
                // its first way's files only that many times. Each way still stops where it would load one of its own
                // files again, as rustc rejects such a cycle, so module paths grow no longer than the files are many.
                // A way that lacks only files that some earlier way lacked too is not followed again, even where no
                // earlier way lacked all of them: following each set of files that some way lacks would take time
                // that grows exponentially with the levels of alternates.
                let shared = sharedAncestors[file]?[module]
                let ancestry = shared?.intersection(entry.ancestors) ?? entry.ancestors
                sharedAncestors[file, default: [:]][module] = ancestry
                guard reached || proven || route != known || ancestry != shared || freed != kept,
                      let facts = declarations[file]
                else { continue }
                let ancestors = entry.ancestors.union([file])
                let children = entry.file.children(in: facts).compactMap { child in
                    child.resolve(in: available).map { (child: child, target: $0) }
                }
                let groups = Dictionary(grouping: children, by: \.child.module)
                    .filter { Set($0.value.map(\.target.path)).count > 1 }
                    .mapValues { group in
                        RustModules.loadsShared(by: Set(group.map(\.target)), in: declarations, available: available)
                    }
                for (child, target) in children {
                    guard let contents = declarations[target.path], !ancestors.contains(target.path) else { continue }
                    let included = always && facts.unconditional?.contains(child.module) == true
                        && contents.conditional != true
                    let loaded = Module(crate: module.crate, path: module.path + child.module)
                    var next = PendingModule(
                        file: target,
                        module: loaded,
                        unconditional: included,
                        ancestors: ancestors
                    )
                    next.route = freed[ChildLoad(module: child.module, file: target)] ?? route
                    next.route.marked = route.marked || child.marked
                    if let loads = groups[child.module] {
                        next.route.branch[loaded] = target.path
                        next.route.free = false
                        next.sharedLoads = loads.isEmpty ? nil : SharedLoads(route: route, loads: loads)
                    }
                    pending.append(next)
                }
            }
            for (file, modules) in routes {
                let marked = Set(modules.filter(\.value.marked).keys)
                if !marked.isEmpty {
                    followed.markedLoads[file] = marked
                }
                let common = modules.values.reduce(LoadRoute?.none) { $0?.common(with: $1) ?? $1 }
                if let common, !common.free {
                    followed.alternates[file] = AlternateFiles(chosen: common.branch, exact: common.exact)
                }
            }
            return followed
        }

        private static func declarationContext(for sources: [String: SourceSnapshot]) -> RevisionContext {
            var result = RevisionContext()
            for snapshot in sources.values.sorted(by: { $0.path < $1.path }) {
                if let context = snapshot.rustRevisionContext {
                    result.merge(context)
                }
            }
            for snapshot in sources.values {
                result.modules[snapshot.path] = RustModules.declarations(from: snapshot.rustFacts)
            }
            return result
        }

        /// Resolves the owner of a qualified call or type within this revision. A path that starts with `::` names
        /// an external crate, but in Rust 2015 it begins at the crate root, as `crate::` does: there it names the
        /// root's module of its first segment, or what the root's own `use` of that name binds, private ones included
        /// as every module lies inside the root, or a module of that name that one of the root's globs brings in
        /// where the glob's source exposes it to the root, and an analyzed crate of that name only where the root has
        /// none of these.
        package func qualifierModules(
            _ segments: [String], from module: Module, imports: [Import], absolute: Bool
        ) -> Set<Module> {
            qualifierModules(segments, from: module, imports: imports, absolute: absolute, reading: RootReading())
        }

        /// `qualifierModules(_:from:imports:absolute:)`, where a 2015 path that starts with `::` starts none of the
        /// root reads that `reading` has in progress, those the path is already being read through. A chain of them so
        /// ends where it would start one of them again, however many modules it probes on the way.
        func qualifierModules(
            _ segments: [String], from module: Module, imports: [Import], absolute: Bool, reading: RootReading
        ) -> Set<Module> {
            guard let expansion = expansion(
                segments, from: module, imports: imports, absolute: absolute, reading: reading
            ) else { return [] }
            return qualifierModules(expansion, from: module, reading: reading)
        }

        func expansion(
            _ segments: [String], from module: Module, imports: [Import], absolute: Bool, reading: RootReading
        ) -> ExpandedImport? {
            RustModules.expandImports(
                segments,
                imports: imports,
                absolute: absolute,
                qualifier: true,
                localModule: { declaresModule(.init(crate: module.crate, path: module.path + [$0])) },
                importsModule: { importsModule($0, from: module, reading: reading) }
            )
        }

        func qualifierModules(
            _ expansion: ExpandedImport, from module: Module, reading: RootReading
        ) -> Set<Module> {
            let path = expansion.path
            guard let first = path.first else { return expansion.absolute ? [] : [module] }
            let rest = Array(path.dropFirst())
            let local = Module(crate: module.crate, path: module.path + path)
            if !expansion.absolute {
                switch first {
                case "crate": return [Module(crate: module.crate, path: rest)]
                case "self": return [Module(crate: module.crate, path: module.path + rest)]
                case "super":
                    let levels = path.prefix { $0 == "super" }.count
                    guard levels <= module.path.count else { return [] }
                    return [Module(
                        crate: module.crate,
                        path: Array(module.path.dropLast(levels)) + path.dropFirst(levels)
                    )]
                default:
                    if declaresModule(.init(crate: module.crate, path: module.path + [first])) {
                        return [local]
                    }
                }
            }
            let external = externalCrates[first, default: []].subtracting([module.crate])
            if expansion.absolute, !expansion.externCrate, let root = absolutePathRoot(of: module),
               let modules = rootModules(path, at: root, reading: reading, external: external)
            {
                return modules
            }
            if expansion.absolute || !external.isEmpty {
                return Set(external.map { Module(crate: $0, path: rest) })
            }
            return [local]
        }

        /// Whether a `use` declaration in the module names a module the analyzed files declare, which lets a
        /// qualifier expand through an import named like its own head (`RustModules.expandImports`). The root reads
        /// that `reading` has in progress are not started again.
        private func importsModule(_ binding: Import, from module: Module, reading: RootReading) -> Bool {
            qualifierModules(binding.path, from: module, imports: [], absolute: binding.absolute, reading: reading)
                .contains(where: declaresModule)
        }

        package func isTest(_ path: String) -> Bool {
            !productionTestNamedFiles.contains(path) && SourcePathRole.isTest(path)
        }

        package func declaresModule(_ module: Module) -> Bool {
            declaredModules.contains(module)
        }

        package func modules(at path: String) -> Set<Module> {
            files[path] ?? [Module(crate: RustModules.crate(ofPath: path), path: RustModules.module(ofPath: path))]
        }

        func agreedPath(of entity: SourceEntity) -> [String]? {
            let paths = Set(modules(of: entity).map(\.path))
            return paths.count == 1 ? paths.first : nil
        }

        package func modules(of entity: SourceEntity) -> Set<Module> {
            let inline = RustModules.inlineModules(of: entity)
            return Set(modules(at: entity.path).map { Module(crate: $0.crate, path: $0.path + inline) })
        }
    }
}
