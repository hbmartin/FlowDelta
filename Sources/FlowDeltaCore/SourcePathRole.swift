/// Whether a repository path holds tests or production code, by the directory and file naming conventions of the
/// supported languages and their test runners.
public enum SourcePathRole {
    /// Whether a `/`-separated path is a test path: a directory on it (not the file name) is `Tests`, `tests`,
    /// `test`, `__tests__`, `__mocks__`, `testdata`, `spec` or `specs`, or ends in `Tests`; or the file name matches
    /// `*_test.go`, `test_*.py`, `*_test.py`, `conftest.py`, `*.test.<ext>`, `*.spec.<ext>` or `*Tests.swift`.
    ///
    /// Names compare case-sensitively, and empty components (from a leading, trailing or repeated `/`) are ignored.
    public static func isTest(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        guard let name = components.last else { return false }
        return components.dropLast().contains(where: isTestDirectory) || isTestFileName(name)
    }

    private static let testDirectories: Set<Substring> = [
        "Tests", "tests", "test", "__tests__", "__mocks__", "testdata", "spec", "specs"
    ]

    private static func isTestDirectory(_ name: Substring) -> Bool {
        testDirectories.contains(name) || name.hasSuffix("Tests")
    }

    private static func isTestFileName(_ name: Substring) -> Bool {
        if name == "conftest.py" || name.hasSuffix("_test.go") || name.hasSuffix("_test.py")
            || name.hasSuffix("Tests.swift") || name == "tests.rs" || name.hasSuffix("_test.rs")
            || name.hasSuffix("_tests.rs")
        {
            return true
        }
        if name.hasPrefix("test_"), name.hasSuffix(".py") {
            return true
        }
        // `*.test.<ext>` and `*.spec.<ext>`: the name without its extension ends in `.test` or `.spec`.
        guard let dot = name.lastIndex(of: "."), name.index(after: dot) < name.endIndex else { return false }
        let stem = name[..<dot]
        return stem.hasSuffix(".test") || stem.hasSuffix(".spec")
    }
}
