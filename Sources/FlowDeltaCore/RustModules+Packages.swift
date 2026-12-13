package extension RustModules.Index {
    /// The library crate of the Cargo package that a binary, test, example or bench crate belongs to, which that crate
    /// names by the package's name: `pkg/src/lib.rs` for `pkg/src/main.rs`, `pkg/src/bin/tool.rs`, `pkg/src/bin/tool`
    /// or `pkg/tests/api.rs`, or the provisional `pkg/src` crate when no analyzed file is `pkg/src/lib.rs`. Empty for a
    /// library, for a crate of no package and for a package with no analyzed library.
    func packageLibraries(of crate: String) -> Set<String> {
        librariesByCrate[crate] ?? []
    }

    /// Each crate's package library (`packageLibraries(of:)`), among the crates of one revision.
    internal static func packageLibraries(among crates: Set<String>) -> [String: Set<String>] {
        crates.reduce(into: [:]) { result, crate in
            guard let source = RustModules.packageSource(ofTarget: crate) else { return }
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
    static func packageSource(ofTarget crate: String) -> String? {
        let parts = crate.split(separator: "/").map(String.init)
        if let container = targetContainer(in: parts) {
            return (parts[..<container] + ["src"]).joined(separator: "/")
        }
        guard let source = parts.lastIndex(of: "src") else { return nil }
        let target = parts[(source + 1)...]
        guard target.elementsEqual(["main.rs"]) || target.first == "bin" else { return nil }
        return parts[...source].joined(separator: "/")
    }

    /// The closest conventional integration target marker. A directly nested `src/tests` remains a module.
    static func targetContainer(in parts: [String]) -> Int? {
        guard let index = parts.lastIndex(where: { ["tests", "examples", "benches"].contains($0) }) else {
            return nil
        }
        guard let source = parts.lastIndex(of: "src") else { return index }
        return index > source + 1 ? index : nil
    }

    package static func packageSource(ofFile path: String) -> String? {
        let parts = path.split(separator: "/").dropLast().map(String.init)
        if let container = targetContainer(in: parts) {
            return (parts[..<container] + ["src"]).joined(separator: "/")
        }
        return parts.lastIndex(of: "src").map { parts[...$0].joined(separator: "/") }
    }
}
