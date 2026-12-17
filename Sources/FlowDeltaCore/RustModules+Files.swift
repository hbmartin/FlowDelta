import Foundation
import SwiftTreeSitter

package extension RustModules {
    internal struct ModulePathOverride: Codable, Hashable, Sendable {
        let module: [String]
        let path: String
    }

    struct ModuleFileChild: Sendable {
        package let module: [String]
        package let files: [ModuleFile]
        /// Whether `#[no_implicit_prelude]` marks every `mod` item without a body that loads the file as the module
        /// (`ModuleDeclarations.marksFile(of:path:)`).
        var marked = false

        /// Both conventional file names must be checked before either can establish ownership.
        package func resolve(in available: Set<String>) -> ModuleFile? {
            let candidates = files.filter { available.contains($0.path) }
            return candidates.count == 1 ? candidates.first : nil
        }
    }

    /// The alternate files that every way that `mod` items take to a file goes through, for a file that no way
    /// reaches without one (`Index.compatibility(of:with:)`).
    struct AlternateFiles: Equatable, Sendable {
        /// The file that every way loads, for each module that alternate `mod` items load from distinct files and for
        /// which every way loads the same one.
        let chosen: [Module: String]
        /// Whether every way loads the same alternate files, so that `chosen` names each of them.
        let exact: Bool
    }

    /// What every way that `mod` items take to a file as a module says about the code in it.
    internal struct LoadRoute: Equatable {
        /// The file that every way loads for each module on it that alternate `mod` items load from distinct files
        /// (`Index.compatibility(of:with:)`). A module for which the ways load distinct files has none, and neither
        /// does one whose alternates each load the file, or a file on the way to it, alike (`SharedLoads`).
        var branch: [Module: String] = [:]
        /// Whether `#[no_implicit_prelude]` marks one of the `mod` items without a body on every way
        /// (`ModuleFileChild.marked`), which takes the prelude from every file that the way then loads.
        var marked = false
        /// Whether every way loads the same alternate files, so that `branch` names each of them.
        var exact = true
        /// Whether some way loads none of the alternate files.
        var free = true

        /// What both this and another way say: the files that both load for a module, a marker on both, whether
        /// both load the same alternate files, and whether either loads none.
        func common(with other: LoadRoute) -> LoadRoute {
            LoadRoute(
                branch: branch.filter { other.branch[$0.key] == $0.value },
                marked: marked && other.marked,
                exact: exact && other.exact && branch == other.branch,
                free: free || other.free
            )
        }
    }

    /// A file that a `mod` item without a body loads, by the module's path in the file that declares it.
    internal struct ChildLoad: Hashable {
        let module: [String]
        let file: ModuleFile
    }

    /// The files that every one of the alternate files of a module loads alike and with no configuration predicate,
    /// with the route of the file that declares the alternates. Whichever alternate compiles, it loads them, so they
    /// load wherever that file does, and they take its route rather than the choice of one alternate
    /// (`loadsShared(by:in:available:)`).
    internal struct SharedLoads: Equatable {
        let route: LoadRoute
        let loads: Set<ChildLoad>

        /// The route of the file that declares the alternates, where `load` is one of the shared loads.
        func route(of load: ChildLoad) -> LoadRoute? {
            loads.contains(load) ? route : nil
        }
    }

    /// The files that each of the alternate files loads as the same module wherever it compiles: by a `mod` item that
    /// has no alternates in it, and that no configuration predicate gates, on the item, on an inline module around
    /// it or inside the file it loads (`ModuleDeclarations.unconditional`, `ModuleDeclarations.conditional`), as
    /// `followDeclarations` asks of a file that a module loads in every configuration. A predicate may hold under one
    /// choice among the alternates and fail under another, so a file that one of them loads only under a predicate
    /// is not shared, nor is one that it loads only under alternates of its own, or one of the alternates, which so
    /// loads itself or another where it compiles. Where one of them is not read, none is.
    internal static func loadsShared(
        by alternates: Set<ModuleFile>, in declarations: [String: ModuleDeclarations], available: Set<String>
    ) -> Set<ChildLoad> {
        let paths = Set(alternates.map(\.path))
        var shared: Set<ChildLoad>?
        for alternate in alternates {
            guard let facts = declarations[alternate.path] else { return [] }
            let unconditional = Set(facts.unconditional ?? [])
            let loads = alternate.children(in: facts).compactMap { child in
                child.resolve(in: available).map { ChildLoad(module: child.module, file: $0) }
            }
            let single = Dictionary(grouping: loads, by: \.module).filter { Set($0.value.map(\.file.path)).count == 1 }
            let unique = Set(loads.filter { load in
                single[load.module] != nil && !paths.contains(load.file.path) && unconditional.contains(load.module)
                    && declarations[load.file.path]?.conditional != true
            })
            shared = shared.map { $0.intersection(unique) } ?? unique
        }
        return shared ?? []
    }

    /// Whether code in one file compiles with code in another, as alternate `mod` items load them
    /// (`Index.compatibility(of:with:)`).
    enum FileCompatibility: Sendable {
        /// In some configuration, both files compile, and the one compiles wherever the other does.
        case compatible
        /// In some configuration, both files compile, but in some other the other file may compile without the one,
        /// as the one compiles only under choices of alternate files that the other does not need.
        case conditional
        /// The files may compile together in some configuration, or in none.
        case uncertain
        /// In no configuration do both files compile.
        case separate
    }

    /// A source file and the directory rules its inclusion gives to its child modules.
    struct ModuleFile: Hashable, Sendable {
        package let path: String
        private let relative: String?

        package init(root path: String) {
            self.init(path: path, relative: nil)
        }

        private init(path: String, relative: String?) {
            self.path = path
            self.relative = relative
        }

        /// The files that the `mod` items without a body declare, one child for each module and, where alternate
        /// items gated by opposite configuration predicates load distinct files by `#[path]`, one for each file, as
        /// each is the module where its item compiles.
        package func children(in declarations: ModuleDeclarations) -> [ModuleFileChild] {
            let overrides = Dictionary(grouping: declarations.modulePaths ?? [], by: \.module)
                .mapValues { Set($0.map(\.path)) }
            var seen: Set<[String]> = []
            return declarations.external.filter { seen.insert($0).inserted }.flatMap { module -> [ModuleFileChild] in
                guard let name = module.last,
                      let location = moduleDirectory(for: module.dropLast(), overrides: overrides)
                else { return [] }
                if let paths = overrides[module] {
                    return paths.sorted().compactMap { path in
                        guard let file = Self.join(location.direct, path), !file.isEmpty else { return nil }
                        // A path-loaded file looks for its own children alongside itself, like mod.rs.
                        return ModuleFileChild(
                            module: module,
                            files: [.init(path: file, relative: nil)],
                            marked: declarations.marksFile(of: module, path: path)
                        )
                    }
                }
                guard let stem = Self.join(location.conventional, name), !stem.isEmpty else { return [] }
                return [ModuleFileChild(
                    module: module,
                    files: [.init(path: stem + ".rs", relative: name), .init(path: stem + "/mod.rs", relative: nil)],
                    marked: declarations.marksFile(of: module, path: nil)
                )]
            }
        }

        private func moduleDirectory(
            for inline: ArraySlice<String>, overrides: [[String]: Set<String>]
        ) -> (direct: String, conventional: String)? {
            var direct = MemberImports.directory(of: path)
            var conventional = relative.flatMap { Self.join(direct, $0) } ?? direct
            var scope: [String] = []
            for name in inline {
                scope.append(name)
                if let paths = overrides[scope] {
                    guard paths.count == 1, let override = paths.first, let next = Self.join(direct, override)
                    else { return nil }
                    direct = next
                } else {
                    guard let next = Self.join(conventional, name) else { return nil }
                    direct = next
                }
                conventional = direct
            }
            return (direct, conventional)
        }

        private static func join(_ base: String, _ path: String) -> String? {
            guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
                  !path.contains(where: \.isNewline), !path.utf8.contains(0)
            else { return nil }
            var parts = base.split(separator: "/")
            for component in path.split(separator: "/") where component != "." {
                if component == ".." {
                    guard !parts.isEmpty else { return nil }
                    parts.removeLast()
                } else {
                    parts.append(component)
                }
            }
            return parts.joined(separator: "/")
        }
    }

    /// The file that a `#[path = "..."]` attribute of the `mod` item names, from the first such attribute when there
    /// are several, and an empty path where its value is not a plain string literal; nil without one.
    internal static func modulePathAttribute(of item: Node, in text: NSString) -> String? {
        var previous = item.previousNamedSibling
        var path: String?
        while let sibling = previous,
              ["attribute_item", "line_comment", "block_comment"].contains(sibling.nodeType ?? "")
        {
            if sibling.nodeType == "attribute_item", let attribute = sibling.namedChild(at: 0),
               let name = attribute.namedChild(at: 0), !name.isMissing, name.nodeType == "identifier",
               identifier(text.substring(with: name.range)) == "path", let value = attribute.child(byFieldName: "value")
            {
                path = literalPath(value, in: text) ?? ""
            }
            previous = sibling.previousNamedSibling
        }
        return path
    }

    private static func literalPath(_ node: Node, in text: NSString) -> String? {
        let literal = text.substring(with: node.range)
        switch node.nodeType {
        case "raw_string_literal":
            guard let open = literal.firstIndex(of: "\""), let close = literal.lastIndex(of: "\""), open < close
            else { return nil }
            return String(literal[literal.index(after: open) ..< close])
        case "string_literal":
            // Ordinary unescaped paths (including Unicode) use the literal value directly.
            let contents = String(literal.dropFirst().dropLast())
            guard contents.contains("\\") else { return contents }
            return try? JSONDecoder().decode(String.self, from: Data(literal.utf8))
        default:
            return nil
        }
    }
}

package extension RustModules.Index {
    /// Whether every way that `mod` items take to some file goes through one of the distinct files that alternate
    /// `mod` items load as a module by `#[path]` (`compatibility(of:with:)`).
    var hasAlternateFiles: Bool {
        !alternates.isEmpty
    }

    /// Whether code in one file compiles with code in the other, such as a caller's, and whether the other may compile
    /// without it. Alternate `mod` items, gated by opposite configuration predicates, can load distinct files as one
    /// module, and only one of these compiles, with what it loads. So the files never compile together when, for one
    /// such module, every way that `mod` items take to the one goes through one of those files, and every way to the
    /// other through another. A file that some way reaches through none of them, or that no `mod` tree reaches,
    /// compiles with every file, and wherever each of them does. One that every way reaches through one of them
    /// compiles with such a file too, but only under that choice, which such a file does not need: it is conditional
    /// for that file, as an inherent method that only one alternate supplies is for a caller outside the alternates,
    /// whose call then reaches a trait method wherever another alternate compiles. Where every way to each of two
    /// files goes through the same alternate files, which agree on each module that both choose, the files compile
    /// together, and the one compiles wherever the other does when the other's choices include each of its own, as
    /// a file's own do; otherwise it is conditional for the other. A file that every alternate of a module loads alike
    /// loads wherever the file that declares the alternates does, so the choice among them does not count for it
    /// (`SharedLoads`). Whether any other two compile together is uncertain, as where one compiles under either of two
    /// choices and the other under neither, which no one module tells apart: comparing each way to the one with each
    /// way to the other takes time that grows exponentially with the levels of alternates that load the same files.
    func compatibility(of file: String, with other: String) -> RustModules.FileCompatibility {
        guard file != other, let mine = alternates[file] else { return .compatible }
        guard let theirs = alternates[other] else { return .conditional }
        if mine.chosen.contains(where: { module, chosen in theirs.chosen[module].map { $0 != chosen } ?? false }) {
            return .separate
        }
        guard mine.exact, theirs.exact else { return .uncertain }
        return mine.chosen.allSatisfy { theirs.chosen[$0.key] == $0.value } ? .compatible : .conditional
    }

    /// Whether code in the file may compile with code in some other file under some choices of alternate files and
    /// not under others (`compatibility(of:with:)`): every way to it goes through an alternate file, and the ways to
    /// it, or those to some other file, go through distinct ones.
    func mayBeUncertain(_ file: String) -> Bool {
        guard let mine = alternates[file] else { return false }
        return !mine.exact || hasInexactAlternates
    }
}
