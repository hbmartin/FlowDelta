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
        var attributes = PreludeAttributes()
        var pending = [(container: root, module: [String]())]
        while let (container, module) = pending.popLast() {
            var next = container.namedChild(at: 0)
            while let node = next {
                next = node.nextNamedSibling
                switch node.nodeType {
                case "inner_attribute_item":
                    let marker = attribute(node)
                    if marker == "no_implicit_prelude" {
                        attributes.noImplicitPrelude.append(module)
                    } else if marker == "no_std", container.nodeType == "source_file" {
                        attributes.noStd = true
                    }
                case "attribute_item" where attribute(node) == "no_implicit_prelude":
                    var item = node.nextNamedSibling
                    while let sibling = item,
                          ["attribute_item", "line_comment", "block_comment"].contains(sibling.nodeType ?? "")
                    {
                        item = sibling.nextNamedSibling
                    }
                    if let item, item.nodeType == "mod_item", let child = name(item.child(byFieldName: "name")) {
                        attributes.noImplicitPrelude.append(module + [child])
                    }
                case "mod_item":
                    if let body = node.child(byFieldName: "body"), let child = name(node.child(byFieldName: "name")) {
                        pending.append((body, module + [child]))
                    }
                default:
                    break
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
            edition: preludes.editions[module.crate] ?? 2021
        )
    }
}
