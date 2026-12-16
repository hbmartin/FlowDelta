extension MemberTypeNames {
    static let standardRustCrates: Set<String> = ["std", "core", "alloc"]

    private static let standardIOTraits: Set<[String]> = [
        ["io", "Read"], ["io", "Write"], ["io", "BufRead"], ["io", "Seek"]
    ]

    static let standardGlobTraits: [[String]: Set<[String]>] = [
        ["fmt"]: [["fmt", "Write"]],
        ["io"]: standardIOTraits,
        ["io", "prelude"]: standardIOTraits
    ]

    /// The futures 0.3 traits, by the facade module that declares them. Its `Future` is core's.
    private static let futuresTraits: [String: String] = [
        "TryFuture": "future", "FutureExt": "future", "TryFutureExt": "future",
        "Sink": "sink", "SinkExt": "sink",
        "Stream": "stream", "TryStream": "stream", "StreamExt": "stream", "TryStreamExt": "stream",
        "AsyncRead": "io", "AsyncWrite": "io", "AsyncBufRead": "io", "AsyncSeek": "io",
        "AsyncReadExt": "io", "AsyncWriteExt": "io", "AsyncBufReadExt": "io", "AsyncSeekExt": "io"
    ]

    /// The extension traits that the futures prelude imports as `_`: their methods are in scope, but not their names.
    private static let futuresAnonymousPreludeTraits: Set<String> = [
        "FutureExt", "TryFutureExt", "SinkExt", "StreamExt", "TryStreamExt",
        "AsyncReadExt", "AsyncWriteExt", "AsyncBufReadExt", "AsyncSeekExt"
    ]

    /// Documented re-exports from the roots of serde and the futures 0.3 facade.
    static let dependencyAliases: [[String]: [String]] = [
        ["serde", "Serialize"]: ["serde", "ser", "Serialize"],
        ["serde", "Serializer"]: ["serde", "ser", "Serializer"],
        ["serde", "Deserialize"]: ["serde", "de", "Deserialize"],
        ["serde", "Deserializer"]: ["serde", "de", "Deserializer"]
    ].merging(futuresTraits.map { name, module in (["futures", name], ["futures", module, name]) }) { $1 }

    static let dependencyPreludeNames: [[String]: [String]] = Dictionary(
        uniqueKeysWithValues: futuresTraits.filter { !futuresAnonymousPreludeTraits.contains($0.key) }
            .map { name, module in (["futures", "prelude", name], ["futures", module, name]) }
            + tokioNamedPreludeTraits.map { (["tokio", "prelude", $0], ["tokio", "io", $0]) }
    )

    /// The paths through which futures re-exports core's `Future`, which identify the standard trait.
    static let dependencyStandardAliases: [[String]: [String]] = [
        ["futures", "Future"]: ["future", "Future"],
        ["futures", "future", "Future"]: ["future", "Future"],
        ["futures", "prelude", "Future"]: ["future", "Future"]
    ]

    /// The traits that dependency preludes are documented to bring into scope, named or as `_`.
    static let dependencyPreludeTraits: [[String]: Set<[String]>] = [
        ["futures", "prelude"]: Set(futuresTraits.map { name, module in ["futures", module, name] }),
        ["tokio", "prelude"]: Set((tokioNamedPreludeTraits + tokioAnonymousPreludeTraits).map { ["tokio", "io", $0] })
    ]

    /// The traits tokio 0.2's prelude names, all `tokio::io`'s. Tokio 0.1's prelude brought in other traits and 1.x
    /// has none, so the prelude's lists are not exhaustive.
    private static let tokioNamedPreludeTraits = ["AsyncBufRead", "AsyncRead", "AsyncWrite"]

    /// The extension traits tokio 0.2's prelude imports as `_`.
    private static let tokioAnonymousPreludeTraits = [
        "AsyncBufReadExt", "AsyncReadExt", "AsyncSeekExt", "AsyncWriteExt"
    ]

    /// The preludes that bring no traits into scope besides those `dependencyPreludeTraits` lists.
    static let exhaustiveDependencyPreludes: Set<[String]> = [["futures", "prelude"]]

    /// The identity of the trait a path into an unanalyzed dependency names through a documented re-export, if any.
    static func documentedDependencyTrait(_ path: [String]) -> RustTraitOrigin? {
        if let standard = dependencyStandardAliases[path] {
            return .standard(standard)
        }
        return (dependencyAliases[path] ?? dependencyPreludeNames[path]).map { .dependency($0) }
    }

    static func dependencyTraitOrigin(_ path: [String]) -> RustTraitOrigin {
        documentedDependencyTrait(path) ?? .dependency(path)
    }

    /// Whether an unanalyzed dependency could re-export its trait to the scope: through an import of a path that can
    /// name the same trait, or through a glob of one of that crate's preludes.
    func rustMayReexportTrait(
        _ origins: Set<RustTraitOrigin>,
        in module: RustModules.Module,
        lookup: RustLookup,
        imports: [RustModules.Import]
    ) -> Bool {
        let paths = origins.compactMap { origin -> [String]? in
            guard case let .dependency(path) = origin else { return nil }
            return path
        }
        guard !paths.isEmpty else { return false }
        if imports.contains(where: { binding in
            guard paths.contains(where: { $0.last == binding.path.last }) else { return false }
            let written = (binding.absolute ? "::" : "") + binding.path.joined(separator: "::")
            let declared = rustImportLookup(binding, file: lookup.file)
            return rustTraitOrigins(written, in: module, lookup: declared, externCrate: binding.externCrate == true)
                .contains { imported in
                    guard case let .dependency(path) = imported else { return false }
                    return paths.contains { Self.dependencyPathsMayNameOneTrait($0, path) }
                }
        }) {
            return true
        }
        return visibleRustGlobs(lookup).contains { glob in
            guard let path = rustExternalGlobPath(.init(file: lookup.file, entry: glob), in: module),
                  let root = path.first, !Self.standardRustCrates.contains(root), path.last == "prelude",
                  !Self.exhaustiveDependencyPreludes.contains(path)
            else { return false }
            return paths.contains { $0.first == root }
        }
    }

    /// Whether the import names the trait, read by its own path where it is declared. An `extern crate` binding names
    /// its crate in every edition (`Import.externCrate`), never what a Rust 2015 crate root binds to the crate's name.
    func rustImportNamesTrait(
        _ binding: RustModules.Import, in module: RustModules.Module, file: String, origins: Set<RustTraitOrigin>
    ) -> Bool {
        let written = (binding.absolute ? "::" : "") + binding.path.joined(separator: "::")
        let lookup = rustImportLookup(binding, file: file)
        let resolved = rustTraitOrigins(written, in: module, lookup: lookup, externCrate: binding.externCrate == true)
        return resolved.count == 1 && resolved.isSubset(of: origins)
    }

    /// Whether two paths into one dependency can name one trait: a crate re-exports traits that its modules
    /// declare at its root and from its preludes, so one of the paths is at the root or in a prelude. Pairing such a
    /// path with a nested one, in either direction (decision M3), is a guess made without the dependency's source: a
    /// dependency can define distinct traits at `dep::Widget` and `dep::widgets::Widget`, which this takes to be one.
    /// The pairing is kept because a crate re-exporting a module's trait at its root is the common case.
    static func dependencyPathsMayNameOneTrait(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard lhs != rhs, lhs.first == rhs.first, lhs.last == rhs.last else { return false }
        return [lhs, rhs].contains { $0.count == 2 || $0.dropLast().last == "prelude" }
    }

    static func standardTraitPath(_ path: [String]) -> [String] {
        guard let name = path.last else { return path }
        let sized = path == ["marker", "Sized"] || path.count == 3 && path.first == "prelude" && name == "Sized"
        if sized || preludeTraits.contains(name) && name != "Sized" {
            return [name]
        }
        return path
    }

    /// Whether the trait is one of those that the implicit prelude brings into method scope in the module, read at
    /// the scope where the code is written when it is given (`rustPreludeTraits(in:lookup:)`), whose identity is its
    /// bare name.
    package func isRustPreludeTrait(
        _ origin: RustTraitOrigin, in module: RustModules.Module, scope: MemberScope? = nil
    ) -> Bool {
        guard case let .standard(path) = origin, path.count == 1, let name = path.first else { return false }
        let lookup = scope.map { RustLookup(file: $0.path, inline: $0.rustInlineModule, offset: $0.rustOffset ?? -1) }
        return rustPreludeTraits(in: module, lookup: lookup).contains(name)
    }

    /// Whether a use or a glob visible in the scope brings the trait in, whatever the implicit prelude does: a named,
    /// renamed or anonymous import of it, a glob of a standard module that exports it, or a glob of an analyzed
    /// module that exports it. A trait that only the implicit prelude brings in has none of these.
    package func rustTraitIsImported(
        _ origins: Set<RustTraitOrigin>, in module: RustModules.Module, scope: MemberScope
    ) -> Bool {
        guard !origins.isEmpty else { return false }
        let lookup = RustLookup(file: scope.path, inline: scope.rustInlineModule, offset: scope.rustOffset ?? -1)
        let imports = visibleRustImports(lookup) + visibleRustAnonymousImports(lookup)
        if imports.contains(where: { rustImportNamesTrait($0, in: module, file: lookup.file, origins: origins) }) {
            return true
        }
        let preludeNames = origins.compactMap { origin -> String? in
            guard case let .standard(path) = origin, path.count == 1 else { return nil }
            return path.first
        }
        if !preludeNames.isEmpty, visibleRustGlobs(lookup).contains(where: { glob in
            guard let path = rustExternalGlobPath(.init(file: lookup.file, entry: glob), in: module) else {
                return false
            }
            return !Self.standardGlobPreludeTraits(path).isDisjoint(with: preludeNames)
        }) {
            return true
        }
        return rustGlobExposesTrait(origins, in: module, lookup: lookup)
    }

    /// The traits that the implicit prelude brings into method scope in the module. Decision M1 keeps them there
    /// whatever shadows their names; this narrows it to the prelude the module actually has, without reversing it.
    /// That is std's, or core's in a `#![no_std]` crate, which has no `ToOwned` or `ToString`; before the 2021
    /// edition it has no `FromIterator`, `TryFrom` or `TryInto`; and under `#[no_implicit_prelude]` there is none.
    /// An unknown edition is taken to be 2021, and a module outside the analyzed crates has std's prelude. Where the
    /// lookup tells the file and the inline modules that the code is written in, the prelude there applies, which an
    /// alternate declaration of the module does not change.
    func rustPreludeTraits(in module: RustModules.Module, lookup: RustLookup? = nil) -> Set<String> {
        guard let index = rustIndex else { return Self.preludeTraits }
        let prelude = lookup.map { index.prelude(of: module, file: $0.file, inline: $0.inline) }
            ?? index.prelude(of: module)
        guard prelude.isImplicit else { return [] }
        switch (prelude.isStandard, prelude.edition >= 2021) {
        case (true, true): return Self.preludeTraits
        case (true, false): return Self.preludeTraitsBefore2021
        case (false, true): return Self.corePreludeTraits
        case (false, false): return Self.corePreludeTraitsBefore2021
        }
    }

    /// The identity of the prelude trait of the name that a glob of the standard module brings into a module whose
    /// own prelude lacks it, if the glob's module exports it. Where the module's prelude has the trait, the prelude
    /// gives it the same identity.
    func rustStandardGlobPreludeTrait(
        _ name: String, glob path: [String], in module: RustModules.Module, lookup: RustLookup
    ) -> Set<RustTraitOrigin> {
        guard Self.standardGlobPreludeTraits(path).contains(name),
              !rustPreludeTraits(in: module, lookup: lookup).contains(name)
        else { return [] }
        return [.standard([name])]
    }

    /// The prelude traits that a glob of the standard module exports: those of a prelude module of std or core, or
    /// those that the module declares. `v1` and the 2015 and 2018 preludes, which are `v1`, have no `FromIterator`,
    /// `TryFrom` or `TryInto`; core's preludes and modules have no `ToOwned` or `ToString`, which are alloc's.
    static func standardGlobPreludeTraits(_ path: [String]) -> Set<String> {
        guard let root = path.first, standardRustCrates.contains(root) else { return [] }
        let module = Array(path.dropFirst())
        if module.count == 2, module[0] == "prelude", root != "alloc" {
            switch module[1] {
            case "v1", "rust_2015", "rust_2018":
                return root == "core" ? corePreludeTraitsBefore2021 : preludeTraitsBefore2021
            case "rust_2021", "rust_2024":
                return root == "core" ? corePreludeTraits : preludeTraits
            default:
                return []
            }
        }
        let declared = Set(preludeTraitModules.filter { $0.value == module }.keys)
        switch root {
        case "core": return declared.intersection(corePreludeTraits)
        case "alloc": return declared.subtracting(corePreludeTraits)
        default: return declared
        }
    }

    /// The standard module that declares each prelude trait.
    private static let preludeTraitModules: [String: [String]] = [
        "AsMut": ["convert"], "AsRef": ["convert"], "From": ["convert"], "Into": ["convert"],
        "TryFrom": ["convert"], "TryInto": ["convert"], "Clone": ["clone"], "Default": ["default"],
        "Copy": ["marker"], "Send": ["marker"], "Sized": ["marker"], "Sync": ["marker"], "Unpin": ["marker"],
        "DoubleEndedIterator": ["iter"], "ExactSizeIterator": ["iter"], "Extend": ["iter"],
        "FromIterator": ["iter"], "IntoIterator": ["iter"], "Iterator": ["iter"],
        "Drop": ["ops"], "Fn": ["ops"], "FnMut": ["ops"], "FnOnce": ["ops"],
        "Eq": ["cmp"], "Ord": ["cmp"], "PartialEq": ["cmp"], "PartialOrd": ["cmp"],
        "ToOwned": ["borrow"], "ToString": ["string"]
    ]

    /// The traits of std's 2021 prelude, which name every trait whose identity is its bare name.
    static let preludeTraits: Set<String> = [
        "AsMut", "AsRef", "Clone", "Copy", "Default", "DoubleEndedIterator", "Drop", "Eq", "ExactSizeIterator",
        "Extend", "Fn", "FnMut", "FnOnce", "From", "FromIterator", "Into", "IntoIterator", "Iterator", "Ord",
        "PartialEq", "PartialOrd", "Send", "Sized", "Sync", "ToOwned", "ToString", "TryFrom", "TryInto", "Unpin"
    ]

    /// The traits of core's 2021 prelude, which lacks alloc's `ToOwned` and `ToString`.
    private static let corePreludeTraits = preludeTraits.subtracting(["ToOwned", "ToString"])

    /// The traits that the 2021 edition added to the prelude.
    private static let edition2021PreludeTraits: Set<String> = ["FromIterator", "TryFrom", "TryInto"]

    private static let preludeTraitsBefore2021 = preludeTraits.subtracting(edition2021PreludeTraits)
    private static let corePreludeTraitsBefore2021 = corePreludeTraits.subtracting(edition2021PreludeTraits)
}
