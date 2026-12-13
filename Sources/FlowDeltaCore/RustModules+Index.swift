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
    }

    static func layout(of path: String) -> Layout {
        let parts = path.split(separator: "/").map(String.init)
        guard let file = parts.last else { return Layout(directory: "", root: nil, module: []) }
        let directories = parts.dropLast()
        let stem = file.hasSuffix(".rs") ? String(file.dropLast(3)) : file
        let container: Int?
        if let target = targetContainer(in: Array(directories)) {
            container = target
        } else if let source = directories.lastIndex(of: "src") {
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
                return Layout(directory: path, root: path, module: [])
            }
            let rootDirectory = parts[...container].joined(separator: "/") + "/" + inner[0]
            let nested = Array(inner.dropFirst())
            if nested.isEmpty, stem == "main" {
                return Layout(directory: rootDirectory, root: rootDirectory, module: [])
            }
            return Layout(directory: rootDirectory, root: nil, module: stem == "mod" ? nested : nested + [stem])
        }
        return Layout(directory: directories.joined(separator: "/"), root: nil, module: [stem])
    }

    /// The modules a file belongs to on one revision. A file can be included by more than one root.
    package struct Index: Equatable, Sendable {
        private let files: [String: Set<Module>]
        private let declaredModules: Set<Module>
        package let externalCrates: [String: Set<String>]
        /// The library crates of each binary, test, example or bench crate's package (`packageLibraries(of:)`).
        let librariesByCrate: [String: Set<String>]

        package init(snapshots: [SourceSnapshot]) {
            let sources = Dictionary(snapshots.lazy.filter { $0.language == .rust }.map { ($0.path, $0) }) { first, _ in
                first
            }
            let (declarations, libraryNames) = Self.declarationContext(for: sources)
            let layouts = Dictionary(uniqueKeysWithValues: declarations.keys.map { ($0, RustModules.layout(of: $0)) })
            var rootsByDirectory: [String: Set<String>] = [:]
            var declaredByRoot: [String: [[String]]] = [:]
            var named: [String: Set<String>] = [:]
            var pending: [(file: String, module: Module, childrenIn: String)] = []
            var resolved: [String: Set<Module>] = [:]
            for (path, layout) in layouts {
                if let root = layout.root {
                    rootsByDirectory[layout.directory, default: []].insert(root)
                    declaredByRoot[root] = declarations[path]?.external ?? []
                    pending.append((path, Module(crate: root, path: []), MemberImports.directory(of: path)))
                }
                let defaultCrate = layout.root ?? layout.directory
                let source = defaultCrate.hasSuffix("/lib.rs")
                    ? String(defaultCrate.dropLast("/lib.rs".count)) : defaultCrate
                if let name = libraryNames[source] ?? RustModules.crateName(ofCrate: defaultCrate) {
                    named[name, default: []].insert(defaultCrate)
                }
            }
            while let (file, module, directory) = pending.popLast() {
                guard resolved[file, default: []].insert(module).inserted else { continue }
                for child in declarations[file]?.external ?? [] {
                    let stem = ([directory].filter { !$0.isEmpty } + child).joined(separator: "/")
                    let candidates = [stem + ".rs", stem + "/mod.rs"].filter { declarations[$0] != nil }
                    guard candidates.count == 1, let target = candidates.first, layouts[target]?.root == nil else {
                        continue
                    }
                    pending.append((target, Module(crate: module.crate, path: module.path + child), stem))
                }
            }
            // A file no changed `mod` tree reaches belongs to the roots of its directory that declare its top module,
            // or to all of them when none does, as a library and a binary share `src/`.
            for (path, layout) in layouts where resolved[path] == nil {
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
                resolved[path] = Set(crates.map { Module(crate: $0, path: layout.module) })
            }
            // A known library root supersedes the provisional root used when only its child files are available.
            for (name, crates) in named {
                named[name] = Set(crates.map { crate in
                    let libraries = rootsByDirectory[crate, default: []].filter { $0.hasSuffix("/lib.rs") }
                    return libraries.count == 1 ? libraries.first ?? crate : crate
                })
            }
            declaredModules = Set(resolved.flatMap { path, modules in
                modules.flatMap { module in
                    [module] + (declarations[path]?.declared ?? []).map {
                        Module(crate: module.crate, path: module.path + $0)
                    }
                }
            })
            files = resolved
            externalCrates = named
            librariesByCrate = Self.packageLibraries(among: Set(resolved.values.joined().map(\.crate)))
        }

        private static func declarationContext(for sources: [String: SourceSnapshot])
            -> ([String: ModuleDeclarations], [String: String])
        {
            var declarations: [String: ModuleDeclarations] = [:]
            var libraryNames: [String: String] = [:]
            for snapshot in sources.values.sorted(by: { $0.path < $1.path }) {
                if let context = snapshot.rustRevisionContext {
                    declarations.merge(context.modules) { first, _ in first }
                    libraryNames.merge(context.libraryNames) { first, _ in first }
                }
                let facts = snapshot.rustFacts
                declarations[snapshot.path] = ModuleDeclarations(
                    external: facts?.externalModules ?? [],
                    declared: facts?.declaredModules ?? []
                )
            }
            return (declarations, libraryNames)
        }

        package func declaresModule(_ module: Module) -> Bool {
            declaredModules.contains(module)
        }

        package func modules(at path: String) -> Set<Module> {
            files[path] ?? [Module(crate: RustModules.crate(ofPath: path), path: RustModules.module(ofPath: path))]
        }

        package func modules(of entity: SourceEntity) -> Set<Module> {
            let inline = RustModules.inlineModules(of: entity)
            return Set(modules(at: entity.path).map { Module(crate: $0.crate, path: $0.path + inline) })
        }
    }
}
