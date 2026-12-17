/// Where Rust items live: crates by Cargo's layout, modules by file path and inline `mod` blocks, and the names a
/// file's `use` declarations bring in. Git comparisons can supplement changed source with revision-specific
/// conventional Cargo package names and module declarations.
package enum RustModules {
    enum UseVisibility: Codable, Hashable, Sendable {
        case unrestricted
        case restricted([String])

        func allows(_ reader: Module?, from declaration: Module) -> Bool {
            guard case let .restricted(path) = self else { return true }
            guard let reader, reader.crate == declaration.crate, let first = path.first else { return false }
            let ancestor: [String]
            switch first {
            case "crate":
                ancestor = Array(path.dropFirst())
            case "self":
                ancestor = declaration.path + path.dropFirst()
            case "super":
                let levels = path.prefix { $0 == "super" }.count
                guard levels <= declaration.path.count else { return false }
                ancestor = Array(declaration.path.dropLast(levels)) + path.dropFirst(levels)
            default:
                // Rust 2015 also permits a crate-relative path without a keyword.
                ancestor = path
            }
            return declaration.path.starts(with: ancestor) && reader.path.starts(with: ancestor)
        }
    }

    /// One name a `use` declaration binds: the full path it names, segment by segment, the name it binds, which is
    /// the path's last segment or its `as` alias, and the inline modules of its file it is declared in, outermost
    /// first, as a `use` binds only in its own module.
    package struct Import: Codable, Hashable, Sendable {
        package let path: [String]
        package let local: String
        package var module: [String] = []
        package var scope: Range<Int>?
        package var absolute = false
        var visibility: UseVisibility?
        /// Whether an `extern crate` item makes the binding, whose path then names the external crate in every
        /// edition, even in Rust 2015 where a path that starts with `::` otherwise begins at the crate root; absent
        /// for a `use` declaration and in earlier encodings.
        package var externCrate: Bool?
    }

    /// A glob `use a::*`: the path it reads every name of, and the inline modules it is declared in.
    package struct Glob: Codable, Hashable, Sendable {
        package let path: [String]
        package let module: [String]
        package var scope: Range<Int>?
        package var absolute = false
        var visibility: UseVisibility?
    }

    /// Optional declaration context from unchanged files on the same revision.
    package struct RevisionContext: Codable, Hashable, Sendable {
        package var modules: [String: ModuleDeclarations] = [:]
        package var libraryNames: [String: String] = [:]
        /// The library's source file, by its package's conventional source directory.
        package var libraryRoots: [String: String]?
        /// A Cargo target source file and the conventional source directory of its package.
        package var targetPackages: [String: String]?
        /// Existing alternate module files unavailable as declarations, kept for ambiguity checks.
        package var unavailableModulePaths: [String]?
        /// The Cargo edition of each package whose manifest was read, by its conventional source directory.
        package var editions: [String: Int]?

        package init() {}

        package mutating func merge(_ context: Self) {
            modules.merge(context.modules) { first, _ in first }
            libraryNames.merge(context.libraryNames) { first, _ in first }
            if let roots = context.libraryRoots {
                libraryRoots = (libraryRoots ?? [:]).merging(roots) { first, _ in first }
            }
            if let unavailable = context.unavailableModulePaths {
                unavailableModulePaths = Set(unavailableModulePaths ?? []).union(unavailable).sorted()
            }
            if let targets = context.targetPackages {
                targetPackages = (targetPackages ?? [:]).merging(targets) {
                    ($0.count, $0) < ($1.count, $1) ? $1 : $0
                }
            }
            if let editions = context.editions {
                self.editions = (self.editions ?? [:]).merging(editions) { first, _ in first }
            }
        }
    }

    struct ArrayLengthConstant: Codable, Hashable, Sendable {
        let path: [String]
        let offset: Int
        let scope: Range<Int>?
        let literal: UInt64?
    }

    struct ValueBinding: Codable, Hashable, Sendable {
        let path: [String]
        let visibility: UseVisibility
    }

    package struct ModuleDeclarations: Codable, Hashable, Sendable {
        let external: [[String]]
        let declared: [[String]]
        /// The visibility of each `mod` item, by its path in the file; absent when the file declares none and in
        /// earlier encodings, where a module's visibility is unknown and the module reads as visible.
        var moduleVisibilities: [ModuleVisibility]?
        var unconditional: [[String]]?
        var modulePaths: [ModulePathOverride]?
        /// True when an inner `#![cfg(...)]` gates the whole file; absent otherwise and in earlier encodings.
        var conditional: Bool?
        var exports: [Import]?
        var exportGlobs: [Glob]?
        var traitGlobs: [Glob]?
        var traitGlobsForLookup: [Glob]? {
            traitGlobs ?? exportGlobs
        }

        var imports: [Import]?
        var anonymousImports: [Import]?
        var anonymousExports: [Import]?
        var globs: [Glob]?
        var valuePaths: [[String]]?
        var valueBindings: [ValueBinding]?
        var arrayLengths: [ArrayLengthConstant]?
        var typePaths: [[String]]?
        /// The paths of `typePaths` whose item a `#[cfg]` or `#[cfg_attr]` of its own may remove, once for each such
        /// item. It is empty where no item of `typePaths` has one, and absent where `typePaths` is and in earlier
        /// encodings, where whether a predicate may remove an item is unknown.
        var conditionalTypePaths: [[String]]?
        /// The file's attributes that change the implicit prelude; absent when it has none and in earlier encodings.
        var prelude: PreludeAttributes?
    }

    package struct ExpandedImport {
        package let path: [String]
        package let absolute: Bool
        package let expanded: Bool
        /// Whether the path's head came through an `extern crate` binding and so names the external crate in every
        /// edition (`Import.externCrate`).
        package var externCrate = false
    }

    /// Expands the visible import at a path's head. A same-name value import can coexist with a local module.
    /// A same-head module alias expands once, preserving the full target and the absolute marker. An import named
    /// like its own head (`use trace::trace;`) more often binds a function or a macro than a module, so a qualifier
    /// expands through it only when `importsModule` has evidence that it names a module. A path that an `extern
    /// crate` item makes (`externCrate`) keeps naming the external crate.
    package static func expandImports(
        _ segments: [String],
        imports: [Import],
        absolute: Bool = false,
        externCrate: Bool = false,
        qualifier: Bool,
        localModule: (String) -> Bool = { _ in false },
        importsModule: (Import) -> Bool = { _ in false }
    ) -> ExpandedImport? {
        var path = segments
        var absolute = absolute
        var externCrate = externCrate
        var visited: Set<String> = []
        while !absolute, let first = path.first {
            let head = typeStem(first)
            guard !["crate", "self", "super", "Self"].contains(head),
                  let binding = imports.filter({ $0.local == head })
                  .min(by: { ($0.scope?.count ?? Int.max) < ($1.scope?.count ?? Int.max) }),
                  let last = binding.path.last
            else { break }
            let sameHead = binding.path.first == head
            if qualifier, sameHead, localModule(head) {
                break
            }
            if qualifier, sameHead, binding.path.count > 1, last == head, !importsModule(binding) {
                break
            }
            guard visited.insert(head).inserted else { return nil }
            path = binding.path.dropLast() + [last + String(first.dropFirst(head.count))] + path.dropFirst()
            absolute = binding.absolute
            externCrate = binding.externCrate == true
            if sameHead {
                break
            }
        }
        return ExpandedImport(path: path, absolute: absolute, expanded: !visited.isEmpty, externCrate: externCrate)
    }

    /// A file's conventional crate identity when no other snapshots are available.
    package static func crate(ofPath path: String) -> String {
        let layout = layout(of: path)
        return layout.root ?? layout.directory
    }

    /// The directory name other crates use for a conventionally located library.
    package static func crateName(ofCrate crate: String) -> String? {
        var parts = crate.split(separator: "/")
        if parts.last == "lib.rs" {
            parts.removeLast()
        }
        guard parts.last == "src" else { return nil }
        parts.removeLast()
        return parts.last.map { $0.replacingOccurrences(of: "-", with: "_") }
    }

    /// A file's conventional module path within its crate.
    package static func module(ofPath path: String) -> [String] {
        layout(of: path).module
    }

    /// The inline modules an entity is declared in, which its qualified name lists before its types: `tests` for
    /// `tests.helper()` or `tests.Cart.total(&self)`.
    package static func inlineModules(of entity: SourceEntity) -> [String] {
        var qualifiers = qualifiers(of: entity.qualifiedName)
        guard !qualifiers.isEmpty else { return [] }
        qualifiers.removeLast()
        return Array(qualifiers.dropLast(min(entity.resolvedContainerPath.count, qualifiers.count)))
    }

    /// The module an entity is declared in, from its crate's root.
    package static func module(of entity: SourceEntity) -> [String] {
        module(ofPath: entity.path) + inlineModules(of: entity)
    }

    package static func pathSegments(_ spelling: String) -> [String] {
        let syntax = RustTypeSpelling(spelling)
        var result: [String] = []
        var turbofish: Set<Int> = []
        var start = 0
        for index in syntax.topLevelOffsets() where syntax.matches("::", at: index) && index >= start {
            if syntax.matches("::<", at: index) {
                turbofish.formUnion([index, index + 1])
            } else {
                let segment = syntax.normalized(start ..< index, omitting: turbofish)
                if !segment.isEmpty {
                    result.append(identifier(segment))
                }
                start = index + 2
            }
        }
        let tail = syntax.normalized(start ..< syntax.count, omitting: turbofish)
        if !tail.isEmpty {
            result.append(identifier(tail))
        }
        return result
    }

    package static func receiverPointee(_ spelling: String) -> String {
        receiverType(spelling).pointee
    }

    package static func receiverIndirections(_ spelling: String) -> [String] {
        receiverType(spelling).indirections
    }

    private static func receiverType(_ spelling: String) -> (pointee: String, indirections: [String]) {
        var type = spelling.drop(while: \.isWhitespace)
        var indirections: [String] = []
        while let symbol = type.first, symbol == "&" || symbol == "*" {
            type = type.dropFirst().drop(while: \.isWhitespace)
            if symbol == "&", type.first == "'" {
                type = type.dropFirst().drop(while: \.isWhitespace)
                    .drop { $0.isLetter || $0.isNumber || $0 == "_" }.drop(while: \.isWhitespace)
            }
            let qualifier = ["mut", "const"].first {
                type.hasPrefix($0) && type.dropFirst($0.count).first
                    .map { !$0.isLetter && !$0.isNumber && $0 != "_" } == true
            } ?? ""
            type = type.dropFirst(qualifier.count).drop(while: \.isWhitespace)
            indirections.append(String(symbol) + qualifier)
        }
        return (String(type), indirections)
    }

    package static func typeStem(_ type: String) -> String {
        String(type.prefix { $0 != "<" })
    }

    package static func qualifiedTrait(in spelling: String) -> (owner: String, trait: String)? {
        guard spelling.hasPrefix("<"), spelling.hasSuffix(">") else { return nil }
        let inner = RustTypeSpelling(String(spelling.dropFirst().dropLast()))
        guard let split = inner.topLevelWord("as") else { return nil }
        let owner = inner.trimmed(0 ..< split.lowerBound)
        let trait = inner.trimmed(split.upperBound ..< inner.count)
        return owner.isEmpty || trait.isEmpty ? nil : (owner, trait)
    }

    package static func trait(of entity: SourceEntity) -> String? {
        qualifiers(of: entity.qualifiedName).dropLast().last.flatMap { qualifiedTrait(in: $0)?.trait }
    }

    /// The dot-separated parts of a qualified name, leaving nested type syntax and literals intact.
    private static func qualifiers(of name: String) -> [String] {
        let spelling = RustTypeSpelling(name)
        var parts: [String] = []
        var start = 0
        for dot in spelling.topLevelOffsets() where spelling.matches(".", at: dot) {
            parts.append(spelling.text(start ..< dot))
            start = dot + 1
        }
        parts.append(spelling.text(start ..< spelling.count))
        return parts
    }
}
