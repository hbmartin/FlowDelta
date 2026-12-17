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
    /// Whether every way that `mod` items take to some file goes through the same one of the distinct files that
    /// alternate `mod` items load as a module by `#[path]` (`separates(_:from:)`).
    var hasAlternateFiles: Bool {
        !branches.isEmpty
    }

    /// Whether code in one file never compiles with code in the other. Alternate `mod` items, gated by opposite
    /// configuration predicates, can load distinct files as one module, and only one of these compiles, with what
    /// it loads. So the files never compile together when, for one such module, every way that `mod` items take to
    /// the one goes through one of those files, and every way to the other through another. A file that some way
    /// reaches through none of them, or that no `mod` tree reaches, compiles with every file. As this reads them, so
    /// do two files that no one module parts, as where one compiles under either of two choices and the other under
    /// neither: comparing each way to the one with each way to the other takes time that grows exponentially with
    /// the levels of alternates that load the same files.
    func separates(_ file: String, from other: String) -> Bool {
        guard file != other, let mine = branches[file], let theirs = branches[other] else { return false }
        return mine.contains { module, chosen in theirs[module].map { $0 != chosen } ?? false }
    }
}
