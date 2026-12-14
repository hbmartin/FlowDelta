package extension RustModules {
    internal struct ModulePathOverride: Codable, Hashable, Sendable {
        let module: [String]
        let path: String
    }

    struct ModuleFileChild: Sendable {
        package let module: [String]
        package let files: [ModuleFile]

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

        package func children(in declarations: ModuleDeclarations) -> [ModuleFileChild] {
            let overrides = Dictionary(grouping: declarations.modulePaths ?? [], by: \.module)
                .mapValues { Set($0.map(\.path)) }
            return declarations.external.compactMap { module in
                guard let name = module.last,
                      let location = moduleDirectory(for: module.dropLast(), overrides: overrides)
                else { return nil }
                if let paths = overrides[module] {
                    guard paths.count == 1, let path = paths.first,
                          let file = Self.join(location.direct, path), !file.isEmpty
                    else { return nil }
                    // A path-loaded file looks for its own children alongside itself, like mod.rs.
                    return ModuleFileChild(module: module, files: [.init(path: file, relative: nil)])
                }
                guard let stem = Self.join(location.conventional, name), !stem.isEmpty else { return nil }
                return ModuleFileChild(module: module, files: [
                    .init(path: stem + ".rs", relative: name),
                    .init(path: stem + "/mod.rs", relative: nil)
                ])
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
}
