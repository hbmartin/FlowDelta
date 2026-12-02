import FlowDeltaCore
import XCTest

/// Coverage paths resolve to repository-relative paths exactly, under a configured root, or by a unique suffix of
/// at least two components; spellings of one file merge, and every miss or ambiguity becomes a diagnostic.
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
            CoveragePathMatch(path: "Sources/A.swift", coveragePaths: ["./Sources/A.swift"], kind: .exact),
            CoveragePathMatch(path: "lib/b.ts", coveragePaths: ["lib\\b.ts"], kind: .exact)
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
        XCTAssertEqual(resolution.match(for: "calc.go")?.coveragePaths, ["github.com/acme/widget/calc.go"])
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
                coveragePaths: ["/Users/me/repo/Sources/Core/Model.swift"],
                kind: .suffix
            ),
            CoveragePathMatch(path: "pkg/x.go", coveragePaths: ["example.com/mod/pkg/x.go"], kind: .suffix)
        ])
    }

    func testCoveragePathShorterThanTheRepositoryPathMatchesBySuffix() {
        let resolution = resolved(["packages/web/src/app.ts"], coverage: ["src/app.ts"])
        XCTAssertEqual(resolution.match(for: "packages/web/src/app.ts")?.kind, .suffix)
    }

    func testAFileNameAloneNeverResolves() {
        // A changed root `index.ts` must not take an unrelated package's `index.ts`.
        let resolution = resolved(
            ["index.ts", "packages/web/src/app.ts"],
            coverage: ["/abs/packages/web/index.ts", "/abs/packages/web/src/app.ts"]
        )
        XCTAssertEqual(resolution.matches.map(\.path), ["packages/web/src/app.ts"])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile])
        XCTAssertEqual(resolution.diagnostics.first?.path, "index.ts")
        XCTAssertEqual(resolution.diagnostics.first?.coveragePaths, ["/abs/packages/web/index.ts"])
        XCTAssertTrue(resolution.diagnostics.first?.message.contains("file name") == true)
        XCTAssertNil(resolution.coverage(for: "index.ts"))

        let shortCoverage = resolved(["packages/web/index.ts"], coverage: ["index.ts"])
        XCTAssertEqual(shortCoverage.matches, [])
        XCTAssertEqual(shortCoverage.diagnostics.map(\.coveragePaths), [["index.ts"]])
    }

    func testASpellingOfAResolvedFileIsNotReusedForAnother() {
        let resolution = resolved(["a/x.go", "x.go"], coverage: ["a/x.go", "/abs/a/x.go"])
        XCTAssertEqual(resolution.matches, [CoveragePathMatch(path: "a/x.go", coveragePaths: ["a/x.go"], kind: .exact)])
        XCTAssertEqual(resolution.diagnostics.map(\.path), ["x.go"])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile])

        let rooted = resolved(["a/x.go", "x.go"], coverage: ["a/x.go", "/abs/a/x.go"], root: "/abs")
        XCTAssertEqual(
            rooted.matches,
            [CoveragePathMatch(path: "a/x.go", coveragePaths: ["/abs/a/x.go", "a/x.go"], kind: .exact)]
        )
        XCTAssertEqual(rooted.diagnostics.map(\.path), ["x.go"])
    }

    func testNestedPathsResolveAndARootFileNeedsMoreThanItsName() {
        let resolution = resolved(
            ["x.go", "a/x.go", "b/x.go"],
            coverage: ["/r/a/x.go", "/r/x.go", "/r/b/x.go"]
        )
        XCTAssertEqual(resolution.matches.map(\.coveragePaths), [["/r/a/x.go"], ["/r/b/x.go"]])
        XCTAssertEqual(resolution.diagnostics.map(\.path), ["x.go"])
        XCTAssertEqual(resolution.diagnostics.first?.coveragePaths, ["/r/x.go"])
    }

    func testSpellingsOfOneFileMergeAcrossTracefiles() throws {
        let data = CoverageData(files: [
            FileCoverage(path: "./src/x.ts", lines: [LineCoverage(line: 0, hits: 1), LineCoverage(line: 1, hits: 0)]),
            FileCoverage(path: "src/x.ts", lines: [LineCoverage(line: 1, hits: 0)]),
            FileCoverage(
                path: "/repo/src/x.ts",
                lines: [LineCoverage(line: 1, hits: 2), LineCoverage(line: 2, hits: 0)]
            ),
            FileCoverage(path: "/repo/build/../src/x.ts", lines: [LineCoverage(line: 3, hits: 1)])
        ])
        let resolution = CoveragePathResolver(root: "/repo").resolve(["src/x.ts"], in: data)
        XCTAssertEqual(resolution.diagnostics, [])
        XCTAssertEqual(resolution.matches, [CoveragePathMatch(
            path: "src/x.ts",
            coveragePaths: ["./src/x.ts", "/repo/build/../src/x.ts", "/repo/src/x.ts", "src/x.ts"],
            kind: .exact
        )])
        XCTAssertEqual(try XCTUnwrap(resolution.coverage(for: "src/x.ts")).lines, [
            LineCoverage(line: 0, hits: 1),
            LineCoverage(line: 1, hits: 2),
            LineCoverage(line: 2, hits: 0),
            LineCoverage(line: 3, hits: 1)
        ])
    }

    func testAmbiguousSuffixesBecomeDiagnostics() {
        let resolution = resolved(
            ["Sources/Util.swift"],
            coverage: ["/r/A/Sources/Util.swift", "/r/B/Sources/Util.swift"]
        )
        XCTAssertEqual(resolution.matches, [])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.ambiguousFile])
        XCTAssertEqual(
            resolution.diagnostics.first?.coveragePaths,
            ["/r/A/Sources/Util.swift", "/r/B/Sources/Util.swift"]
        )
        XCTAssertEqual(resolution.diagnostics.first?.path, "Sources/Util.swift")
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
        // `src/x.go` matches both changed files by two components, but `a/src/x.go` has a three-component match.
        let resolution = resolved(["a/src/x.go", "b/src/x.go"], coverage: ["/r/a/src/x.go", "src/x.go"])
        XCTAssertEqual(resolution.match(for: "a/src/x.go")?.coveragePaths, ["/r/a/src/x.go"])
        XCTAssertEqual(resolution.match(for: "b/src/x.go")?.coveragePaths, ["src/x.go"])
        XCTAssertEqual(resolution.diagnostics, [])
    }

    func testMissesBecomeDiagnosticsSortedByPath() {
        let resolution = resolved(["z.py", "a.py", "a.py", ""], coverage: ["b.py", "tests/a_test.py"])
        XCTAssertEqual(resolution.matches, [])
        XCTAssertEqual(resolution.diagnostics.map(\.path), ["a.py", "z.py"])
        XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile, .unmatchedFile])
        XCTAssertEqual(resolution.diagnostics.map(\.severity), [.warning, .warning])
        XCTAssertEqual(resolution.diagnostics.map(\.coveragePaths), [[], []])
    }

    func testResolutionIgnoresInputOrder() {
        let paths = ["a/x.go", "b/x.go", "x.go", "c/y.go", "lib/Util.swift", "src/z.ts"]
        let keys = [
            "/r/a/x.go", "/r/b/x.go", "/r/x.go", "c/y.go", "/r/A/lib/Util.swift", "/r/B/lib/Util.swift",
            "./src/z.ts", "src/z.ts"
        ]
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
