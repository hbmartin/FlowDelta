import FlowDeltaCore
import XCTest

/// A coverage path is read as Git reads a repository path, with `/` alone, and that reading stands when it can name
/// a changed file. Otherwise `\` also separates its components, as tools on Windows write them.
final class CoveragePathReadingTests: XCTestCase {
    private func coverage(_ paths: [String]) -> CoverageData {
        CoverageData(files: paths.map { FileCoverage(path: $0, lines: [LineCoverage(line: 0, hits: 1)]) })
    }

    /// A host that turns suffix matching off has matched coverage to repository paths already, so a coverage path
    /// is the repository path it spells, and a `\` in it is part of a name. Coverage for the unchanged
    /// `src\foo.swift` is not given to the changed `src/foo.swift`, under a root or not.
    func testWithoutSuffixMatchingABackslashNeverSeparates() {
        let resolver = CoveragePathResolver(root: "/repo", matchesBySuffix: false)
        for key in ["src\\foo.swift", "/repo/src\\foo.swift"] {
            let resolution = resolver.resolve(["src/foo.swift"], in: coverage([key]))

            XCTAssertEqual(resolution.matches, [], key)
            XCTAssertNil(resolution.coverage(for: "src/foo.swift"), key)
            XCTAssertEqual(resolution.diagnostics.map(\.path), ["src/foo.swift"], key)
            XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile], key)
        }

        let named = resolver.resolve(["src/foo.swift"], in: coverage(["src\\foo.swift", "/repo/src/foo.swift"]))
        XCTAssertEqual(
            named.matches,
            [CoveragePathMatch(path: "src/foo.swift", coveragePaths: ["/repo/src/foo.swift"], kind: .root)]
        )
        XCTAssertEqual(named.diagnostics, [])
    }
}
