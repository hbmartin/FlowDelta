package extension RustModules.Index {
    /// The library crate of the Cargo package that a binary, test, example or bench crate belongs to, which that crate
    /// names by the package's name: `pkg/src/lib.rs` for `pkg/src/main.rs`, `pkg/src/bin/tool.rs`, `pkg/src/bin/tool`
    /// or `pkg/tests/api.rs`, or the provisional `pkg/src` crate when no analyzed file is `pkg/src/lib.rs`. Empty for a
    /// library, for a crate of no package and for a package with no analyzed library.
    func packageLibraries(of crate: String) -> Set<String> {
        librariesByCrate[crate] ?? []
    }

    /// Each crate's package library (`packageLibraries(of:)`), among the crates of one revision.
    internal static func packageLibraries(
        among crates: Set<String>,
        packageSources: Set<String>
    ) -> [String: Set<String>] {
        crates.reduce(into: [:]) { result, crate in
            guard let source = RustModules.packageSource(ofTarget: crate, packageSources: packageSources)
            else { return }
            let library = source + "/lib.rs"
            if crates.contains(library) {
                result[crate] = [library]
            } else if crates.contains(source) {
                result[crate] = [source]
            }
        }
    }
}

extension RustModules {
    /// The `src` directory of the package whose binary, test, example or bench the crate is: `pkg/src` for
    /// `pkg/src/main.rs`, `pkg/src/bin/tool.rs`, `pkg/src/bin/tool`, `pkg/tests/api.rs` or `pkg/examples/demo`, and
    /// `src` for `src/main.rs` at the repository's root. Nil for a library and for any other crate.
    static func packageSource(ofTarget crate: String, packageSources: Set<String>) -> String? {
        let parts = crate.split(separator: "/").map(String.init)
        if let container = targetContainer(in: parts, packageSources: packageSources) {
            return (parts[..<container] + ["src"]).joined(separator: "/")
        }
        guard let source = sourceDirectory(in: parts, packageSources: packageSources) else { return nil }
        let target = parts[(source + 1)...]
        guard target.elementsEqual(["main.rs"]) || target.first == "bin" else { return nil }
        return parts[...source].joined(separator: "/")
    }

    private static let targetDirectories: Set<String> = ["tests", "examples", "benches"]

    static func sourceDirectory(in parts: [String], packageSources: Set<String>) -> Int? {
        let sources = parts.indices.filter { parts[$0] == "src" }
        return sources.last { packageSources.contains(parts[...$0].joined(separator: "/")) } ?? sources.last
    }

    private static func targetPackageSource(in parts: [String], at index: Int) -> String {
        (parts[..<index] + ["src"]).joined(separator: "/")
    }

    static func isProvisionalTarget(in parts: [String], at index: Int, packageSources: Set<String>) -> Bool {
        !packageSources.contains(targetPackageSource(in: parts, at: index))
            && parts[..<index].contains(where: targetDirectories.contains)
    }

    /// A target under an ancestor called src needs evidence of a separate package with its own source directory.
    /// With no src on the path and no known package, the innermost target directory holds the crate, as a package
    /// nested under `examples/` has `tests/` of its own.
    static func targetContainer(in parts: [String], packageSources: Set<String>) -> Int? {
        let candidates = parts.indices.filter { targetDirectories.contains(parts[$0]) }
        let source = sourceDirectory(in: parts, packageSources: packageSources)
        if let known = candidates.last(where: { index in
            (source.map { index > $0 } ?? true)
                && packageSources.contains(targetPackageSource(in: parts, at: index))
        }) {
            return known
        }
        return source == nil ? candidates.last : nil
    }

    /// Before reading the revision, both the enclosing src and a potential target's sibling src are candidates.
    package static func packageSources(ofFile path: String) -> Set<String> {
        let parts = path.split(separator: "/").dropLast().map(String.init)
        var sources = Set(parts.indices.filter { targetDirectories.contains(parts[$0]) }.map {
            targetPackageSource(in: parts, at: $0)
        })
        for source in parts.indices where parts[source] == "src" {
            sources.insert(parts[...source].joined(separator: "/"))
        }
        return sources
    }
}
