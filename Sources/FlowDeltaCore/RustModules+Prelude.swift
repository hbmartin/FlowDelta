import Foundation
import SwiftTreeSitter

package extension RustModules {
    /// A file's attributes that change the implicit prelude: an inner `#![no_std]` at its top, which counts only in a
    /// crate root, and the modules that `#[no_implicit_prelude]` or an inner `#![no_implicit_prelude]` marks, by their
    /// inline path in the file, where the file's own module is the empty path. An attribute that `cfg_attr` applies
    /// is not read, so a crate that is `no_std` only without some feature keeps std's prelude.
    struct PreludeAttributes: Codable, Hashable, Sendable {
        var noStd = false
        var noImplicitPrelude: [[String]] = []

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

    /// The prelude facts of a revision's crates and modules.
    internal struct Preludes: Equatable, Sendable {
        let noStdCrates: Set<String>
        let noImplicitPrelude: Set<Module>
        let editions: [String: Int]

        /// Places each file's attributes in the modules that the file is, in each crate that compiles it.
        init(files: [String: Set<Module>], declarations: [String: ModuleDeclarations], editions: [String: Int]) {
            var noStd: Set<String> = []
            var marked: Set<Module> = []
            for (file, modules) in files {
                guard let attributes = declarations[file]?.prelude else { continue }
                for module in modules {
                    if attributes.noStd, module.path.isEmpty {
                        noStd.insert(module.crate)
                    }
                    marked.formUnion(attributes.noImplicitPrelude.map {
                        Module(crate: module.crate, path: module.path + $0)
                    })
                }
            }
            noStdCrates = noStd
            noImplicitPrelude = marked
            self.editions = editions
        }
    }

    /// The attributes of a file's top level and of its inline modules' bodies that change the implicit prelude.
    /// FlowDelta does not evaluate configuration predicates, so a module that one gates, on its declaration or by an
    /// inner `#![cfg]` in its body, may be an alternate of the declaration that compiles: its `#[no_implicit_prelude]`
    /// markers, and those of the modules inside it, are not read, and the module keeps the implicit prelude.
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
        func gates(_ item: Node) -> Bool {
            guard let attribute = item.namedChild(at: 0), attribute.nodeType == "attribute" else { return false }
            return configurationGatesItem(
                name(attribute.namedChild(at: 0)),
                arguments: attribute.child(byFieldName: "arguments"),
                children: { node in
                    var children: [Node] = []
                    node.enumerateChildren { children.append($0) }
                    return children
                },
                kind: { $0.nodeType ?? "" },
                spelling: name
            )
        }
        func outerAttributes(of item: Node) -> [Node] {
            var attributes: [Node] = []
            var previous = item.previousNamedSibling
            while let sibling = previous,
                  ["attribute_item", "line_comment", "block_comment"].contains(sibling.nodeType ?? "")
            {
                if sibling.nodeType == "attribute_item" {
                    attributes.append(sibling)
                }
                previous = sibling.previousNamedSibling
            }
            return attributes
        }
        var attributes = PreludeAttributes()
        var pending = [(container: root, module: [String]())]
        while let (container, module) = pending.popLast() {
            var items: [Node] = []
            var next = container.namedChild(at: 0)
            while let node = next {
                items.append(node)
                next = node.nextNamedSibling
            }
            let inner = items.filter { $0.nodeType == "inner_attribute_item" }
            if inner.contains(where: { attribute($0) == "no_std" }), container.nodeType == "source_file" {
                attributes.noStd = true
            }
            guard !inner.contains(where: gates) else { continue }
            if inner.contains(where: { attribute($0) == "no_implicit_prelude" }) {
                attributes.noImplicitPrelude.append(module)
            }
            for item in items where item.nodeType == "mod_item" {
                let outer = outerAttributes(of: item)
                guard !outer.contains(where: gates), let child = name(item.child(byFieldName: "name")) else {
                    continue
                }
                if outer.contains(where: { attribute($0) == "no_implicit_prelude" }) {
                    attributes.noImplicitPrelude.append(module + [child])
                }
                if let body = item.child(byFieldName: "body") {
                    pending.append((body, module + [child]))
                }
            }
        }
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
        let marked = !preludes.noImplicitPrelude.isEmpty && (0 ... module.path.count).contains {
            preludes.noImplicitPrelude.contains(.init(crate: module.crate, path: Array(module.path.prefix($0))))
        }
        return .init(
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
