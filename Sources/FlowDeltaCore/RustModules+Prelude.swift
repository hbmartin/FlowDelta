import Foundation
import SwiftTreeSitter

package extension RustModules {
    /// A file's attributes that change the implicit prelude: an inner `#![no_std]` at its top, which counts only in a
    /// crate root, and whether `#[no_implicit_prelude]` or an inner `#![no_implicit_prelude]` marks each module of the
    /// file, by its inline path in the file, where the file's own module is the empty path. Each `mod` item counts on
    /// its own, whatever configuration predicate gates it: the item is marked by its own attribute, by the inner one
    /// of its body or by a module around it in the file that is marked, as such a module has no implicit prelude
    /// wherever the item compiles. An attribute that `cfg_attr` applies is not read, so a crate that is `no_std` only
    /// without some feature keeps std's prelude.
    struct PreludeAttributes: Codable, Hashable, Sendable {
        var noStd = false
        /// The modules that marked `mod` items declare, one for each item, and the file's own when its top is marked.
        var noImplicitPrelude: [[String]] = []
        /// The modules that unmarked `mod` items with a body declare, one for each item; absent when there is none.
        var unmarkedInline: [[String]]?
        /// The modules that unmarked `mod` items without a body declare, one for each item, whose files' inner
        /// attributes then decide; absent when there is none.
        var unmarkedExternal: [[String]]?
        /// The files that marked `mod` items without a body load by `#[path]`, with the modules they declare, one for
        /// each item; absent when there is none and in earlier encodings.
        var markedPaths: [ModulePathOverride]?
        /// The files that unmarked `mod` items without a body load by `#[path]`, as `markedPaths` lists them.
        var unmarkedPaths: [ModulePathOverride]?

        var isEmpty: Bool {
            !noStd && noImplicitPrelude.isEmpty
        }
    }

    /// The implicit prelude of a module (`Index.prelude(of:)`).
    struct Prelude: Hashable, Sendable {
        /// Whether the module has an implicit prelude at all, which `#[no_implicit_prelude]` on the module or on a
        /// module that encloses it takes away.
        package let isImplicit: Bool
        /// Whether the prelude is std's; a `#![no_std]` crate has core's.
        package let isStandard: Bool
        /// The edition of the module's crate, from its package's manifest, and 2021 when that is unknown.
        package let edition: Int
    }

    /// The prelude facts of a revision's crates and modules, and of the places in files where code is written.
    internal struct Preludes: Equatable, Sendable {
        let noStdCrates: Set<String>
        let noImplicitPrelude: Set<Module>
        let editions: [String: Int]
        /// The files that mark their own top.
        let markedTops: Set<String>
        /// The inline modules of each file whose every body in the file is marked, by their paths in the file.
        let markedBodies: [String: Set<[String]>]
        /// The modules that an item marks and no unmarked item without a body declares, so that every file that such
        /// an item brings in is marked, whatever an alternate with a body says.
        let markedDeclarations: Set<Module>
        /// The modules that each file is loaded as only by ways through a marked item without a body, its own or one
        /// around it (`ModuleFileChild.marked`), as alternate items can load distinct files by `#[path]`.
        let markedLoads: [String: Set<Module>]

        /// Places each file's attributes in the modules that the file is, in each crate that compiles it. A module is
        /// a crate and a path in it, which alternate `mod` items gated by opposite configuration predicates share.
        /// FlowDelta does not evaluate the predicates, so the module has no implicit prelude only when every item that
        /// declares it is marked, as the one that compiles then is. An item without a body is also marked when every
        /// file of its module marks its own top, and a module that no item declares, such as a crate root, is marked
        /// when its files are. A file without attributes marks nothing, so all of its `mod` items are unmarked.
        init(
            files: [String: Set<Module>],
            declarations: [String: ModuleDeclarations],
            editions: [String: Int],
            markedLoads: [String: Set<Module>] = [:]
        ) {
            var noStd: Set<String> = []
            var marked: Set<Module> = []
            var markedFiles: Set<Module> = []
            var unmarkedFiles: Set<Module> = []
            var unmarkedInline: Set<Module> = []
            var unmarkedExternal: Set<Module> = []
            var markedTops: Set<String> = []
            var markedBodies: [String: Set<[String]>] = [:]
            for (file, modules) in files {
                let facts = declarations[file]
                let attributes = facts?.prelude
                let external = attributes.map { $0.unmarkedExternal ?? [] } ?? facts?.external ?? []
                let inline = attributes.map { $0.unmarkedInline ?? [] } ?? facts.map(Self.inlineDeclarations) ?? []
                if let own = attributes?.noImplicitPrelude, !own.isEmpty {
                    if own.contains([]) {
                        markedTops.insert(file)
                    }
                    let bodies = Set(own.filter { !$0.isEmpty }).subtracting(inline)
                    if !bodies.isEmpty {
                        markedBodies[file] = bodies
                    }
                }
                for module in modules {
                    func place(_ paths: [[String]]) -> [Module] {
                        paths.map { Module(crate: module.crate, path: module.path + $0) }
                    }
                    if attributes?.noStd == true, module.path.isEmpty {
                        noStd.insert(module.crate)
                    }
                    let own = attributes?.noImplicitPrelude ?? []
                    if own.contains([]) {
                        markedFiles.insert(module)
                    } else {
                        unmarkedFiles.insert(module)
                    }
                    marked.formUnion(place(own.filter { !$0.isEmpty }))
                    unmarkedInline.formUnion(place(inline))
                    unmarkedExternal.formUnion(place(external))
                }
            }
            let declared = marked.union(unmarkedInline).union(unmarkedExternal)
            noStdCrates = noStd
            noImplicitPrelude = marked.union(markedFiles).filter { module in
                let file = markedFiles.contains(module) && !unmarkedFiles.contains(module)
                guard declared.contains(module) else { return file }
                return !unmarkedInline.contains(module) && (file || !unmarkedExternal.contains(module))
            }
            self.editions = editions
            self.markedTops = markedTops
            self.markedBodies = markedBodies
            markedDeclarations = marked.subtracting(unmarkedExternal)
            self.markedLoads = markedLoads
        }

        /// Whether no file or item marks anything.
        var isUnmarked: Bool {
            noImplicitPrelude.isEmpty && markedTops.isEmpty && markedBodies.isEmpty && markedDeclarations.isEmpty
                && markedLoads.isEmpty
        }

        /// The modules that a file's `mod` items with a body declare, one for each item.
        private static func inlineDeclarations(_ facts: ModuleDeclarations) -> [[String]] {
            var external = Dictionary(facts.external.map { ($0, 1) }, uniquingKeysWith: +)
            return facts.declared.filter { path in
                guard let count = external[path], count > 0 else { return true }
                external[path] = count - 1
                return false
            }
        }
    }

    /// The attributes of a file's top level and of its inline modules' bodies that change the implicit prelude, and
    /// which `mod` items carry no marker (`PreludeAttributes`).
    internal static func preludeAttributes(in root: Node, text: NSString) -> PreludeAttributes {
        func name(_ node: Node?) -> String? {
            guard let node, node.nodeType == "identifier" else { return nil }
            return identifier(text.substring(with: node.range))
        }
        func attribute(_ item: Node) -> String? {
            guard let attribute = item.namedChild(at: 0), attribute.nodeType == "attribute",
                  attribute.child(byFieldName: "arguments") == nil, attribute.child(byFieldName: "value") == nil
            else { return nil }
            return name(attribute.namedChild(at: 0))
        }
        func items(of container: Node) -> [Node] {
            var items: [Node] = []
            var next = container.namedChild(at: 0)
            while let node = next {
                items.append(node)
                next = node.nextNamedSibling
            }
            return items
        }
        func inner(_ name: String, in items: [Node]) -> Bool {
            items.contains { $0.nodeType == "inner_attribute_item" && attribute($0) == name }
        }
        func hasOuterMarker(_ item: Node) -> Bool {
            var previous = item.previousNamedSibling
            while let sibling = previous,
                  ["attribute_item", "line_comment", "block_comment"].contains(sibling.nodeType ?? "")
            {
                if sibling.nodeType == "attribute_item", attribute(sibling) == "no_implicit_prelude" {
                    return true
                }
                previous = sibling.previousNamedSibling
            }
            return false
        }
        var attributes = PreludeAttributes()
        var inline: [[String]] = []
        var external: [[String]] = []
        var markedPaths: [ModulePathOverride] = []
        var unmarkedPaths: [ModulePathOverride] = []
        let top = items(of: root)
        attributes.noStd = root.nodeType == "source_file" && inner("no_std", in: top)
        let file = inner("no_implicit_prelude", in: top)
        if file {
            attributes.noImplicitPrelude.append([])
        }
        var pending = [(items: top, module: [String](), marked: file)]
        while let (items, module, enclosing) = pending.popLast() {
            for item in items where item.nodeType == "mod_item" {
                guard let child = name(item.child(byFieldName: "name")) else { continue }
                let body = item.child(byFieldName: "body").map(items(of:))
                let inside = body.map { inner("no_implicit_prelude", in: $0) } ?? false
                let marked = enclosing || hasOuterMarker(item) || inside
                if body == nil, let path = modulePathAttribute(of: item, in: text) {
                    let loaded = ModulePathOverride(module: module + [child], path: path)
                    if marked {
                        markedPaths.append(loaded)
                    } else {
                        unmarkedPaths.append(loaded)
                    }
                }
                if marked {
                    attributes.noImplicitPrelude.append(module + [child])
                } else if body == nil {
                    external.append(module + [child])
                } else {
                    inline.append(module + [child])
                }
                if let body {
                    pending.append((body, module + [child], marked))
                }
            }
        }
        attributes.unmarkedInline = inline.isEmpty ? nil : inline
        attributes.unmarkedExternal = external.isEmpty ? nil : external
        attributes.markedPaths = markedPaths.isEmpty ? nil : markedPaths
        attributes.unmarkedPaths = unmarkedPaths.isEmpty ? nil : unmarkedPaths
        return attributes
    }
}

extension RustModules.FileFacts {
    /// The facts with the prelude attributes of the file whose syntax tree is `root`.
    func readingPrelude(of root: Node, in text: String) -> Self {
        var facts = self
        facts.prelude = RustModules.preludeAttributes(in: root, text: text as NSString)
        return facts
    }
}

extension RustModules.ModuleDeclarations {
    /// The declarations with the file's prelude attributes, which are absent when the file has none.
    func with(prelude: RustModules.PreludeAttributes?) -> Self {
        var declarations = self
        declarations.prelude = prelude?.isEmpty == false ? prelude : nil
        return declarations
    }

    /// Whether `#[no_implicit_prelude]` marks every `mod` item without a body in the file that declares `module` and
    /// loads `path` by `#[path]`, or, without a `path`, the module's conventional file. Where the attributes list no
    /// such item's path, as in earlier encodings, every unmarked item without a body that declares the module counts.
    func marksFile(of module: [String], path: String?) -> Bool {
        guard let prelude else { return false }
        if let path, prelude.markedPaths != nil || prelude.unmarkedPaths != nil {
            let item = RustModules.ModulePathOverride(module: module, path: path)
            return prelude.markedPaths?.contains(item) == true && prelude.unmarkedPaths?.contains(item) != true
        }
        return prelude.noImplicitPrelude.contains(module) && prelude.unmarkedExternal?.contains(module) != true
    }
}

extension RustModules.Index {
    /// The edition of each crate whose package's manifest says one, by the package's source directory: a target's
    /// package (`RustModules.packageSource(ofTarget:packageSources:)`), or the package whose library the crate is.
    static func editions(
        of crates: Set<String>, context: RustModules.RevisionContext, sources: Set<String>, libraries: [String: String]
    ) -> [String: Int] {
        guard let editions = context.editions, !editions.isEmpty else { return [:] }
        let targets = context.targetPackages ?? [:]
        return Dictionary(uniqueKeysWithValues: crates.compactMap { crate in
            let source = targets[crate] ?? RustModules.packageSource(ofTarget: crate, packageSources: sources)
                ?? libraries.first { $0.value == crate }?.key
            return source.flatMap { editions[$0] }.map { (crate, $0) }
        })
    }
}

package extension RustModules.Index {
    /// The implicit prelude of the module: none where `#[no_implicit_prelude]` marks it or a module that encloses it,
    /// core's in a crate whose root says `#![no_std]`, and std's otherwise, of the crate's Cargo edition.
    func prelude(of module: RustModules.Module) -> RustModules.Prelude {
        prelude(of: module, marked: hasMarkedAncestor(module, through: module.path.count))
    }

    /// The implicit prelude of code written in the file, inside its inline modules `inline`, which compiles in
    /// `module`, one of the file's modules followed by `inline`. The code compiles only where its file or inline body
    /// does, so where it is written decides, whatever an alternate declaration of the module says: a marker at the
    /// top of the file, on every item without a body that declares the file's module, on an item without a body on
    /// every way that loads the file itself, as alternate items can load distinct files by `#[path]` and those files
    /// load their own children, or on every body in the file at `inline` takes the prelude away. The modules around
    /// the file's own module count as `prelude(of:)` reads them, and the module's own answer applies where the file
    /// does not compile it.
    func prelude(of module: RustModules.Module, file: String, inline: [String]) -> RustModules.Prelude {
        guard !preludes.isUnmarked else { return prelude(of: module, marked: false) }
        let depth = module.path.count - inline.count
        let own = RustModules.Module(crate: module.crate, path: Array(module.path.prefix(max(depth, 0))))
        guard depth >= 0, module.path.dropFirst(depth).elementsEqual(inline), modules(at: file).contains(own)
        else { return prelude(of: module) }
        let marked = hasMarkedAncestor(own, through: depth - 1) || preludes.markedTops.contains(file)
            || preludes.markedDeclarations.contains(own) || preludes.markedLoads[file]?.contains(own) == true
            || preludes.markedBodies[file]?.contains(inline) == true
        return prelude(of: module, marked: marked)
    }

    /// Whether a module that `#[no_implicit_prelude]` marks is the module or one around it, up to `depth` segments.
    private func hasMarkedAncestor(_ module: RustModules.Module, through depth: Int) -> Bool {
        !preludes.noImplicitPrelude.isEmpty && depth >= 0 && (0 ... depth).contains {
            preludes.noImplicitPrelude.contains(.init(crate: module.crate, path: Array(module.path.prefix($0))))
        }
    }

    private func prelude(of module: RustModules.Module, marked: Bool) -> RustModules.Prelude {
        .init(
            isImplicit: !marked,
            isStandard: !preludes.noStdCrates.contains(module.crate),
            edition: edition(of: module.crate)
        )
    }

    /// The Cargo edition of the crate's package, and 2021 when that is unknown.
    func edition(of crate: String) -> Int {
        preludes.editions[crate] ?? 2021
    }

    /// The crate root, where a path in the module that starts with `::` begins in Rust 2015; nil from 2018 on, where
    /// such a path names an external crate.
    func absolutePathRoot(of module: RustModules.Module) -> RustModules.Module? {
        edition(of: module.crate) < 2018 ? .init(crate: module.crate, path: []) : nil
    }

    /// Whether every crate that compiles the entity's file begins a path that starts with `::` at its root.
    func startsAbsolutePathsAtRoot(of entity: SourceEntity) -> Bool {
        let modules = modules(at: entity.path)
        return !modules.isEmpty && modules.allSatisfy { absolutePathRoot(of: $0) != nil }
    }
}
