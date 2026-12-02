import FlowDeltaCore
import XCTest

/// Coverage paths resolve to repository-relative paths exactly, under a configured root, or by a unique suffix,
/// and every miss or ambiguity becomes a diagnostic.
final class CoveragePathResolverTests: XCTestCase {
    private func coverage(_ paths: [String]) -> CoverageData {
        CoverageData(files: paths.map { FileCoverage(path: $0, lines: [LineCoverage(line: 0, hits: 1)]) })
    }

    private func resolved(
        _ paths: [String],
        coverage keys: [String],
        root: String? = nil
    ) -> CoveragePathResolution {
        CoveragePathResolver(root: root).resolve(paths, in: coverage(keys))
    }

    func testExactPathsWinOverSuffixesAndNormalizeSeparators() {
        let resolution = resolved(
            ["Sources/A.swift", "lib/b.ts"],
            coverage: ["/checkout/Sources/A.swift", "./Sources/A.swift", "lib\\b.ts"]
        )
        XCTAssertEqual(resolution.matches, [
            CoveragePathMatch(path: "Sources/A.swift", coveragePath: "./Sources/A.swift", kind: .exact),
            CoveragePathMatch(path: "lib/b.ts", coveragePath: "lib\\b.ts", kind: .exact)
        ])
        XCTAssertEqual(resolution.diagnostics, [])
    }

    func testRootPrefixIsStrippedBeforeSuffixMatching() {
        let resolution = resolved(
            ["internal/calc/calc.go", "calc.go"],
            coverage: ["github.com/acme/widget/internal/calc/calc.go", "github.com/acme/widget/calc.go"],
            root: "github.com/acme/widget/"
        )
        XCTAssertEqual(resolution.matches.map(\.kind), [.root, .root])
        XCTAssertEqual(resolution.match(for: "calc.go")?.coveragePath, "github.com/acme/widget/calc.go")
        XCTAssertEqual(resolution.diagnostics, [])
    }

    func testUniqueSuffixMatchesAbsoluteAndModulePaths() {
        let resolution = resolved(
            ["Sources/Core/Model.swift", "pkg/x.go"],
            coverage: ["/Users/me/repo/Sources/Core/Model.swift", "example.com/mod/pkg/x.go", "/other/Unrelated.swift"]
        )
        XCTAssertEqual(resolution.matches, [
            CoveragePathMatch(
                path: "Sources/Core/Model.swift",
                coveragePath: "/Users/me/repo/Sources/Core/Model.swift",
                kind: .suffix
            ),
            CoveragePathMatch(path: "pkg/x.go", coveragePath: "example.com/mod/pkg/x.go", kind: .suffix)
        ])
    }

    func testCoveragePathShorterThanTheRepositoryPathMatchesBySuffix() {
        let resolution = resolved(["packages/web/src/app.ts"], coverage: ["src/app.ts"])
        XCTAssertEqual(resolution.match(for: "packages/web/src/app.ts")?.kind, .suffix)
    }

    func testLongestSharedSuffixDecidesBetweenNestedPaths() {
        let resolution = resolved(
            ["x.go", "a/x.go", "b/x.go"],
            coverage: ["/r/a/x.go", "/r/x.go", "/r/b/x.go"]
        )
        XCTAssertEqual(resolution.matches.map(\.coveragePath), ["/r/a/x.go", "/r/b/x.go", "/r/x.go"])
        XCTAssertEqual(resolution.diagnostics, [])
    }

    func testAmbiguousSuffixesBecomeDiagnostics() {
        let resolution = resolved(["Util.swift"], coverage: ["/r/A/Util.swift", "/r/B/Util.swift"])
        XCTAssertEqual(resolution.matches, [])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.ambiguousFile])
        XCTAssertEqual(resolution.diagnostics.first?.coveragePaths, ["/r/A/Util.swift", "/r/B/Util.swift"])
        XCTAssertEqual(resolution.diagnostics.first?.path, "Util.swift")
    }

    func testOneCoveragePathMatchingTwoChangedFilesEquallyIsAmbiguousForBoth() {
        let resolution = resolved(["a/src/x.ts", "b/src/x.ts"], coverage: ["src/x.ts"])
        XCTAssertEqual(resolution.matches, [])
        XCTAssertEqual(resolution.diagnostics.map(\.path), ["a/src/x.ts", "b/src/x.ts"])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.ambiguousFile, .ambiguousFile])
        XCTAssertEqual(resolution.diagnostics.first?.coveragePaths, ["src/x.ts"])
        XCTAssertTrue(resolution.diagnostics.first?.message.contains("b/src/x.ts") == true)
    }

    func testAPathBetterExplainedElsewhereIsNotARival() {
        // `x.go` matches both changed files by one component, but `a/x.go` has a two-component match of its own.
        let resolution = resolved(["a/x.go", "b/x.go"], coverage: ["/r/a/x.go", "x.go"])
        XCTAssertEqual(resolution.match(for: "a/x.go")?.coveragePath, "/r/a/x.go")
        XCTAssertEqual(resolution.match(for: "b/x.go")?.coveragePath, "x.go")
        XCTAssertEqual(resolution.diagnostics, [])
    }

    func testExactMatchesWithSeveralSpellingsAreAmbiguous() {
        let resolution = resolved(["a.js"], coverage: ["a.js", "./a.js"])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.ambiguousFile])
        XCTAssertEqual(resolution.diagnostics.first?.coveragePaths, ["./a.js", "a.js"])
    }

    func testMissesBecomeDiagnosticsSortedByPath() {
        let resolution = resolved(["z.py", "a.py", "a.py", ""], coverage: ["b.py", "tests/a_test.py"])
        XCTAssertEqual(resolution.matches, [])
        XCTAssertEqual(resolution.diagnostics.map(\.path), ["a.py", "z.py"])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile, .unmatchedFile])
        XCTAssertEqual(resolution.diagnostics.map(\.severity), [.warning, .warning])
    }

    func testResolutionIgnoresInputOrder() {
        let paths = ["a/x.go", "b/x.go", "x.go", "c/y.go", "Util.swift"]
        let keys = ["/r/a/x.go", "/r/b/x.go", "/r/x.go", "y.go", "/r/A/Util.swift", "/r/B/Util.swift"]
        let expected = resolved(paths, coverage: keys)
        var generator = SplitMix64(seed: 17)
        for _ in 0 ..< 8 {
            XCTAssertEqual(
                resolved(shuffled(paths, using: &generator), coverage: shuffled(keys, using: &generator)),
                expected
            )
        }
    }

    private func shuffled(_ values: [String], using generator: inout SplitMix64) -> [String] {
        var values = values
        for index in values.indices.reversed() {
            values.swapAt(index, generator.next(below: index + 1))
        }
        return values
    }
}
