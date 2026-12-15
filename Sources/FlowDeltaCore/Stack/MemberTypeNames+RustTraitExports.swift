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

    /// Documented re-exports from serde::ser and the futures 0.3 facade.
    static let dependencyAliases: [[String]: [String]] = [
        ["serde", "Serialize"]: ["serde", "ser", "Serialize"],
        ["futures", "Sink"]: ["futures", "sink", "Sink"],
        ["futures", "Stream"]: ["futures", "stream", "Stream"]
    ]

    static let dependencyPreludeNames: [[String]: [String]] = [
        ["futures", "prelude", "Sink"]: ["futures", "sink", "Sink"],
        ["futures", "prelude", "Stream"]: ["futures", "stream", "Stream"],
        ["futures", "prelude", "AsyncRead"]: ["futures", "io", "AsyncRead"]
    ]

    static let dependencyPreludeTraits: [[String]: Set<[String]>] = [
        ["futures", "prelude"]: Set(dependencyPreludeNames.values),
        // Tokio 0.2 exported this extension trait anonymously, so it has no named prelude alias.
        ["tokio", "prelude"]: [["tokio", "io", "AsyncWriteExt"]]
    ]

    static func dependencyTraitPath(_ path: [String]) -> [String] {
        dependencyAliases[path] ?? dependencyPreludeNames[path] ?? path
    }

    static func standardTraitPath(_ path: [String]) -> [String] {
        guard let name = path.last else { return path }
        let sized = path == ["marker", "Sized"] || path.count == 3 && path.first == "prelude" && name == "Sized"
        if sized || preludeTraits.contains(name) && name != "Sized" {
            return [name]
        }
        return path
    }

    static let preludeTraits: Set<String> = [
        "AsMut", "AsRef", "Clone", "Copy", "Default", "DoubleEndedIterator", "Drop", "Eq", "ExactSizeIterator",
        "Extend", "Fn", "FnMut", "FnOnce", "From", "FromIterator", "Into", "IntoIterator", "Iterator", "Ord",
        "PartialEq", "PartialOrd", "Send", "Sized", "Sync", "ToOwned", "ToString", "TryFrom", "TryInto"
    ]
}
