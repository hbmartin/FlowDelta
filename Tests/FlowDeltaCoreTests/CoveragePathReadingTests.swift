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

    /// A root's prefix is read as the coverage path it leads is. Read as Git reads it, `/ci/repo\copy` leads
    /// `/ci/repo\copy/src\foo.swift` and leaves `src\foo.swift`, so the coverage is that file's and never its
    /// sibling `src/foo.swift`'s, with or without suffix matching, under a plain root or an exclusive one.
    func testARootsPrefixIsReadAsThePathItLeads() {
        let key = "/ci/repo\\copy/src\\foo.swift"
        let expected = [CoveragePathMatch(path: "src\\foo.swift", coveragePaths: [key], kind: .root)]
        for exclusive in [false, true] {
            for matchesBySuffix in [true, false] {
                let resolver = CoveragePathResolver(
                    roots: [CoverageRoot(prefix: "/ci/repo\\copy", exclusive: exclusive)],
                    matchesBySuffix: matchesBySuffix
                )
                let context = "exclusive: \(exclusive), matchesBySuffix: \(matchesBySuffix)"

                let alone = resolver.resolve(["src\\foo.swift"], in: coverage([key]))
                XCTAssertEqual(alone.matches, expected, context)
                XCTAssertEqual(alone.diagnostics, [], context)

                let both = resolver.resolve(["src/foo.swift", "src\\foo.swift"], in: coverage([key]))
                XCTAssertEqual(both.matches, expected, context)
                XCTAssertNil(both.coverage(for: "src/foo.swift"), context)
                XCTAssertEqual(both.diagnostics.map(\.path), ["src/foo.swift"], context)
                XCTAssertEqual(both.diagnostics.map(\.code), [.unmatchedFile], context)
            }
        }
    }

    /// A prefix a tool on Windows wrote still leads the paths written beside it, with `\` or with `/`, when the Git
    /// reading names no changed file.
    func testAWindowsPrefixStillLeadsWindowsPaths() {
        let keys = ["C:\\ci\\checkout\\src\\foo.swift", "C:/ci/checkout/src/foo.swift"]
        for root in [
            CoverageRoot(prefix: "C:\\ci\\checkout"),
            CoverageRoot(prefix: "C:\\ci\\checkout", exclusive: true)
        ] {
            let resolution = CoveragePathResolver(roots: [root]).resolve(
                ["src/foo.swift", "nested/src/foo.swift"],
                in: coverage(keys)
            )
            XCTAssertEqual(
                resolution.matches,
                [CoveragePathMatch(path: "src/foo.swift", coveragePaths: keys, kind: .root)],
                "exclusive: \(root.isExclusive)"
            )
        }
    }
}
