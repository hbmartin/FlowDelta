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

    private func resolved(
        _ paths: [String],
        coverage keys: [String],
        roots: [CoverageRoot]
    ) -> CoveragePathResolution {
        CoveragePathResolver(roots: roots).resolve(paths, in: coverage(keys))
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

    func testRootsFromTwoCheckoutsResolveOneReport() {
        let resolution = resolved(
            ["main.ts", "src/x.ts"],
            coverage: ["/runner/work/repo/main.ts", "/agent/checkout/src/x.ts", "/runner/work/repo/src/x.ts"],
            roots: [CoverageRoot(prefix: "/runner/work/repo"), CoverageRoot(prefix: "/agent/checkout")]
        )
        XCTAssertEqual(resolution.matches, [
            CoveragePathMatch(path: "main.ts", coveragePaths: ["/runner/work/repo/main.ts"], kind: .root),
            CoveragePathMatch(
                path: "src/x.ts",
                coveragePaths: ["/agent/checkout/src/x.ts", "/runner/work/repo/src/x.ts"],
                kind: .root
            )
        ])
        XCTAssertEqual(resolution.diagnostics, [])
    }

    func testGoModulesReadUnderTheirDirectories() {
        let roots = [
            CoverageRoot(prefix: "example.com/m"),
            CoverageRoot(prefix: "example.com/m/tools", directory: "tools"),
            CoverageRoot(prefix: "example.com/linter", directory: "./lint/")
        ]
        let resolution = resolved(
            ["calc.go", "tools/gen.go", "lint/main.go"],
            coverage: ["example.com/m/calc.go", "example.com/m/tools/gen.go", "example.com/linter/main.go"],
            roots: roots
        )
        XCTAssertEqual(resolution.matches, [
            CoveragePathMatch(path: "calc.go", coveragePaths: ["example.com/m/calc.go"], kind: .root),
            CoveragePathMatch(path: "lint/main.go", coveragePaths: ["example.com/linter/main.go"], kind: .root),
            CoveragePathMatch(path: "tools/gen.go", coveragePaths: ["example.com/m/tools/gen.go"], kind: .root)
        ])
        XCTAssertEqual(resolution.diagnostics, [])

        let rootOnly = resolved(["lint/main.go"], coverage: ["example.com/linter/main.go"], root: "example.com/m")
        XCTAssertEqual(rootOnly.matches, [], "Only the file name is shared without the module's root")
        XCTAssertEqual(rootOnly.diagnostics.map(\.code), [.unmatchedFile])
    }

    func testTheRootWithTheLongestPrefixWins() {
        let shorter = CoverageRoot(prefix: "/ci")
        let longer = CoverageRoot(prefix: "/ci/vendor", directory: "third_party")
        for roots in [[shorter, longer], [longer, shorter]] {
            let resolution = resolved(
                ["third_party/lib/a.c", "src/b.c"],
                coverage: ["/ci/vendor/lib/a.c", "/ci/src/b.c"],
                roots: roots
            )
            XCTAssertEqual(resolution.matches, [
                CoveragePathMatch(path: "src/b.c", coveragePaths: ["/ci/src/b.c"], kind: .root),
                CoveragePathMatch(path: "third_party/lib/a.c", coveragePaths: ["/ci/vendor/lib/a.c"], kind: .root)
            ])
            XCTAssertEqual(resolution.diagnostics, [])
        }
    }

    func testOfRootsWithTheSamePrefixTheFirstWins() {
        let first = CoverageRoot(prefix: "/ci", directory: "a")
        let second = CoverageRoot(prefix: "/ci/", directory: "b")
        let paths = ["a/x/y.go", "b/x/y.go"]
        let resolution = resolved(paths, coverage: ["/ci/x/y.go"], roots: [first, second])
        XCTAssertEqual(resolution.matches.map(\.path), ["a/x/y.go"])
        XCTAssertEqual(resolution.match(for: "a/x/y.go")?.kind, .root)
        XCTAssertEqual(resolution.diagnostics.map(\.path), ["b/x/y.go"])

        let swapped = resolved(paths, coverage: ["/ci/x/y.go"], roots: [second, first])
        XCTAssertEqual(swapped.matches.map(\.path), ["b/x/y.go"])
    }

    func testAPathNamingAChangedFileStaysAsWrittenUnlessItsRootHasADirectory() {
        let paths = ["tools/gen/a.go", "cmd/gen/a.go", "gen/a.go"]
        let atTheRoot = resolved(paths, coverage: ["tools/gen/a.go"], roots: [CoverageRoot(prefix: "tools")])
        XCTAssertEqual(
            atTheRoot.matches,
            [CoveragePathMatch(path: "tools/gen/a.go", coveragePaths: ["tools/gen/a.go"], kind: .exact)]
        )
        XCTAssertEqual(atTheRoot.diagnostics.map(\.path), ["cmd/gen/a.go", "gen/a.go"])

        let inADirectory = resolved(
            paths,
            coverage: ["tools/gen/a.go"],
            roots: [CoverageRoot(prefix: "tools", directory: "cmd")]
        )
        XCTAssertEqual(
            inADirectory.matches,
            [CoveragePathMatch(path: "cmd/gen/a.go", coveragePaths: ["tools/gen/a.go"], kind: .root)]
        )
        XCTAssertEqual(inADirectory.diagnostics.map(\.path), ["gen/a.go", "tools/gen/a.go"])
    }

    func testARootNeedsPrefixComponentsAndAPathLongerThanItsPrefix() {
        let rootless = resolved(
            ["lib/a.go"],
            coverage: ["/a.go"],
            roots: [CoverageRoot(prefix: "/", directory: "lib"), CoverageRoot(prefix: "", directory: "lib")]
        )
        XCTAssertEqual(rootless.matches, [])

        let bare = resolved(["tools"], coverage: ["example.com/tools"], roots: [
            CoverageRoot(prefix: "example.com/tools", directory: "tools")
        ])
        XCTAssertEqual(bare.matches, [], "The prefix alone names no file under it")
    }

    func testRootReadsTheFirstRootAtTheRepositoryRoot() {
        XCTAssertEqual(CoveragePathResolver(root: "/repo").roots, [CoverageRoot(prefix: "/repo")])
        XCTAssertEqual(CoveragePathResolver(root: "/repo").root, "/repo")
        XCTAssertEqual(
            CoveragePathResolver(root: "/repo"),
            CoveragePathResolver(roots: [CoverageRoot(prefix: "/repo")])
        )
        XCTAssertEqual(CoveragePathResolver().roots, [])
        XCTAssertNil(CoveragePathResolver(root: nil).root)
        let tools = CoverageRoot(prefix: "example.com/tools", directory: "tools")
        XCTAssertNil(CoveragePathResolver(roots: [tools]).root)
        XCTAssertEqual(
            CoveragePathResolver(roots: [
                tools,
                CoverageRoot(prefix: "/a", directory: "./"),
                CoverageRoot(prefix: "/b")
            ])
            .root,
            "/a"
        )

        var options = FlowCoverageOptions(root: "/repo", noise: .hideCosmetic)
        XCTAssertEqual(options.roots, [CoverageRoot(prefix: "/repo")])
        XCTAssertEqual(options.root, "/repo")
        options.roots.insert(tools, at: 0)
        XCTAssertEqual(options.root, "/repo")
        options.root = "/ci"
        XCTAssertEqual(options, FlowCoverageOptions(roots: [CoverageRoot(prefix: "/ci")], noise: .hideCosmetic))
        options.root = nil
        XCTAssertEqual(options.roots, [])
        XCTAssertEqual(FlowCoverageOptions.default.roots, [])
        XCTAssertEqual(FlowCoverageOptions(roots: [tools]).noise, .showAll)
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

    /// A host that already matched coverage to repository-relative paths turns suffix matching off, so coverage it
    /// left out of a file is not given to that file because its path ends the same way.
    func testWithoutSuffixMatchingOnlyExactAndRootedPathsResolve() {
        let paths = ["src/foo.swift", "lib/bar.swift", "app/baz.swift"]
        let keys = ["vendor/src/foo.swift", "lib/bar.swift", "/ci/app/baz.swift"]
        XCTAssertEqual(
            CoveragePathResolver(root: "/ci").resolve(paths, in: coverage(keys)).match(for: "src/foo.swift")?.kind,
            .suffix
        )

        let exact = CoveragePathResolver(root: "/ci", matchesBySuffix: false).resolve(paths, in: coverage(keys))

        XCTAssertEqual(exact.matches, [
            CoveragePathMatch(path: "app/baz.swift", coveragePaths: ["/ci/app/baz.swift"], kind: .root),
            CoveragePathMatch(path: "lib/bar.swift", coveragePaths: ["lib/bar.swift"], kind: .exact)
        ])
        XCTAssertEqual(exact.diagnostics.map(\.path), ["src/foo.swift"])
        XCTAssertEqual(exact.diagnostics.map(\.code), [.unmatchedFile])
        XCTAssertEqual(exact.diagnostics.map(\.coveragePaths), [[]], "Without suffixes, no file-name hint either")
        XCTAssertTrue(FlowCoverageOptions().matchesBySuffix)
        XCTAssertFalse(FlowCoverageOptions(root: "/ci", matchesBySuffix: false).matchesBySuffix)
    }

    /// Matching by suffix walks each coverage path's components, so it takes time in proportion to the paths, not to
    /// how many changed files share a file name, as thousands of `src/index.ts` in a monorepo do.
    func testManyFilesSharingAFileNameResolveInOnePassEach() {
        let count = 20000
        let paths = (0 ..< count).map { "packages/p\($0)/src/index.ts" }
        let keys = (0 ..< count).map { "/ci/checkout/packages/p\($0)/src/index.ts" } + ["src/index.ts"]

        let resolution = resolved(paths, coverage: keys)

        XCTAssertEqual(resolution.matches.count, count)
        XCTAssertEqual(Set(resolution.matches.map(\.kind)), [.suffix])
        XCTAssertEqual(resolution.match(for: "packages/p7/src/index.ts")?.coveragePaths, [
            "/ci/checkout/packages/p7/src/index.ts"
        ])
        XCTAssertEqual(resolution.diagnostics, [], "src/index.ts explains every file less well than its own path")
    }

    /// A coverage path that ends thousands of changed files already resolved is set aside without gathering them,
    /// and with every changed file resolved, nothing is matched by suffix at all. So 49 short paths nested in 4,000
    /// deep ones cost their own components, not the files below them.
    func testNestedSuffixesOfResolvedFilesCostOnlyTheirOwnComponents() {
        let count = 4000
        let tail = (0 ..< 49).map { "c\($0)" } + ["file.swift"]
        let paths = (0 ..< count).map { "p\($0)/q\($0)/" + tail.joined(separator: "/") }
        let nested = (2 ... tail.count).map { tail.suffix($0).joined(separator: "/") }
        XCTAssertEqual(nested.count, 49)
        let resolver = CoveragePathResolver()

        let all = resolver.resolveCountingSuffixWork(paths, in: coverage(paths + nested))
        XCTAssertEqual(all.resolution.matches.count, count)
        XCTAssertEqual(Set(all.resolution.matches.map(\.kind)), [.exact])
        XCTAssertEqual(all.resolution.diagnostics, [])
        XCTAssertEqual(all.suffixWork, 0, "Every changed file is resolved, so nothing is matched by suffix")

        let other = resolver.resolveCountingSuffixWork(paths + ["other/x.swift"], in: coverage(paths + nested))
        XCTAssertEqual(other.resolution.matches, all.resolution.matches)
        XCTAssertEqual(other.resolution.diagnostics.map(\.path), ["other/x.swift"])
        XCTAssertEqual(other.resolution.diagnostics.map(\.code), [.unmatchedFile])
        let walked = (2 ... tail.count).reduce(0, +)
        XCTAssertEqual(other.suffixWork, walked, "Each nested path walks its components and is set aside")
    }

    /// Matching by suffix builds a tree of the changed files' components only when some coverage file is left for
    /// it: one that no changed file took, read under no root that says where its files are. Without one, every
    /// changed file left is unmatched, so thousands of changed files beside one coverage file cost no tree. The tree
    /// of the changed files whose names hold a `\` holds those files alone.
    func testNoSuffixTreeIsBuiltWithoutCoverageLeftToMatch() {
        let count = 1000
        let paths = (0 ..< count).map { "p\($0)/src/file.swift" }
        let resolver = CoveragePathResolver()
        func assertUnmatched(_ resolution: CoveragePathResolution, _ unmatched: [String], _ context: String) {
            XCTAssertEqual(resolution.diagnostics.map(\.path), unmatched.sorted(), context)
            XCTAssertEqual(Set(resolution.diagnostics.map(\.code)), [.unmatchedFile], context)
            XCTAssertEqual(resolution.diagnostics.flatMap(\.coveragePaths), [], context)
        }

        let suffix = resolver.resolveCountingSuffixWork(paths, in: coverage(["/ci/p0/src/file.swift"]))
        XCTAssertEqual(suffix.resolution.matches.map(\.kind), [.suffix])
        XCTAssertGreaterThan(suffix.suffixTreeNodes, 0, "A coverage file is left, so the tree is built to match it")

        let exact = resolver.resolveCountingSuffixWork(paths, in: coverage(["p0/src/file.swift"]))
        XCTAssertEqual(exact.resolution.matches.map(\.kind), [.exact])
        assertUnmatched(exact.resolution, Array(paths.dropFirst()), "exact")
        XCTAssertEqual(exact.suffixWork, 0)
        XCTAssertEqual(exact.suffixTreeNodes, 0, "The one coverage file was taken, so no tree was built")

        let placed = CoveragePathResolver(roots: [CoverageRoot(prefix: "/ci", directory: "lib")])
            .resolveCountingSuffixWork(paths, in: coverage(["/ci/p0/src/file.swift"]))
        XCTAssertEqual(placed.resolution.matches, [])
        assertUnmatched(placed.resolution, paths, "placed")
        XCTAssertEqual(placed.suffixTreeNodes, 0, "The one coverage file is where its root says, so no tree was built")

        let odd = resolver.resolveCountingSuffixWork(paths + ["a/odd\\name.swift"], in: coverage(["p0/src/file.swift"]))
        assertUnmatched(odd.resolution, Array(paths.dropFirst()) + ["a/odd\\name.swift"], "odd")
        XCTAssertEqual(odd.suffixTreeNodes, 2, "Only the changed file whose name holds a \\ is in a tree")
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

    /// A changed file ties on every coverage file that ends with its path, and shares only a file name with every
    /// coverage file of that name, so thousands of them can match it. Its diagnostic keeps them all, but its message
    /// names a few and counts the rest.
    func testAFileTiedOnManyCoverageFilesNamesAFewAndCountsTheRest() throws {
        let count = 1000
        let tied = resolved(["src/index.ts"], coverage: (0 ..< count).map { "/ci/a\($0)/src/index.ts" })

        XCTAssertEqual(tied.matches, [])
        let ambiguous = try XCTUnwrap(tied.diagnostics.first)
        XCTAssertEqual(ambiguous.code, .ambiguousFile)
        XCTAssertEqual(ambiguous.coveragePaths.count, count)
        XCTAssertEqual(
            ambiguous.message,
            "1000 coverage files match src/index.ts (/ci/a0/src/index.ts, /ci/a1/src/index.ts, /ci/a10/src/index.ts "
                + "and 997 more), so its changes have unknown coverage. A coverage root can choose between them."
        )

        let named = resolved(["index.ts"], coverage: (0 ..< count).map { "/ci/a\($0)/index.ts" })

        XCTAssertEqual(named.matches, [])
        let nameOnly = try XCTUnwrap(named.diagnostics.first)
        XCTAssertEqual(nameOnly.code, .unmatchedFile)
        XCTAssertEqual(nameOnly.coveragePaths.count, count)
        XCTAssertLessThan(nameOnly.message.utf8.count, 300, nameOnly.message)

        let few = resolved(["src/index.ts"], coverage: ["/ci/a0/src/index.ts", "/ci/a1/src/index.ts"])
        XCTAssertEqual(
            few.diagnostics.first?.message,
            "2 coverage files match src/index.ts (/ci/a0/src/index.ts, /ci/a1/src/index.ts), so its changes have "
                + "unknown coverage. A coverage root can choose between them."
        )
    }

    /// One coverage file that ends thousands of changed files equally is ambiguous for each of them. Each diagnostic
    /// names only the first few of the others and counts the rest, so neither the work nor the messages grow with
    /// the square of the files, and a few ties are still named in full.
    func testFilesTiedOnOneCoverageFileNameAFewRivalsAndCountTheRest() throws {
        let count = 5000
        let resolution = resolved((0 ..< count).map { "d\($0)/shared/a.go" }, coverage: ["shared/a.go"])

        XCTAssertEqual(resolution.matches, [])
        XCTAssertEqual(resolution.diagnostics.count, count)
        XCTAssertEqual(Set(resolution.diagnostics.map(\.code)), [.ambiguousFile])
        XCTAssertEqual(Set(resolution.diagnostics.map(\.coveragePaths)), [["shared/a.go"]])
        let first = try XCTUnwrap(resolution.diagnostics.first { $0.path == "d0/shared/a.go" })
        XCTAssertEqual(
            first.message,
            "Coverage for shared/a.go matches d0/shared/a.go and 4999 other changed files equally (d1/shared/a.go, "
                + "d10/shared/a.go, d100/shared/a.go and 4996 more), so their changes have unknown coverage."
        )
        let second = try XCTUnwrap(resolution.diagnostics.first { $0.path == "d1/shared/a.go" })
        XCTAssertTrue(second.message.contains("(d0/shared/a.go, d10/shared/a.go, d100/shared/a.go and 4996 more)"))
        XCTAssertLessThan(resolution.diagnostics.map(\.message.utf8.count).max() ?? .max, 250)

        let few = resolved(["a/src/x.ts", "b/src/x.ts", "c/src/x.ts", "d/src/x.ts"], coverage: ["src/x.ts"])
        XCTAssertEqual(
            few.diagnostics.first?.message,
            "Coverage for src/x.ts matches a/src/x.ts and b/src/x.ts, c/src/x.ts, d/src/x.ts equally, so their "
                + "changes have unknown coverage."
        )
    }

    /// Git separates a repository path with `/` alone, so a coverage path that names the file `src\foo.swift` as
    /// written, plainly or under a root, is that file and never `src/foo.swift`, with or without suffix matching. With
    /// it, a path a tool on Windows wrote still matches `src/foo.swift` when it names no file as written.
    func testABackslashSeparatesOnlyWhenTheGitReadingNamesNoChangedFile() {
        let paths = ["src/foo.swift", "src\\foo.swift"]
        for matchesBySuffix in [true, false] {
            let resolver = CoveragePathResolver(root: "/repo", matchesBySuffix: matchesBySuffix)
            for (key, kind) in [("src\\foo.swift", CoveragePathMatchKind.exact), ("/repo/src\\foo.swift", .root)] {
                let resolution = resolver.resolve(paths, in: coverage([key]))

                XCTAssertEqual(
                    resolution.matches,
                    [CoveragePathMatch(path: "src\\foo.swift", coveragePaths: [key], kind: kind)],
                    "\(key), matchesBySuffix: \(matchesBySuffix)"
                )
                XCTAssertNil(resolution.coverage(for: "src/foo.swift"))
                XCTAssertEqual(resolution.diagnostics.map(\.path), ["src/foo.swift"])
                XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile])
            }
        }

        let both = CoveragePathResolver(matchesBySuffix: false)
            .resolve(paths, in: coverage(["src/foo.swift", "src\\foo.swift"]))
        XCTAssertEqual(both.matches, [
            CoveragePathMatch(path: "src/foo.swift", coveragePaths: ["src/foo.swift"], kind: .exact),
            CoveragePathMatch(path: "src\\foo.swift", coveragePaths: ["src\\foo.swift"], kind: .exact)
        ])

        let alone = CoveragePathResolver().resolve(["src/foo.swift"], in: coverage(["src\\foo.swift"]))
        XCTAssertEqual(alone.matches.map(\.path), ["src/foo.swift"], "Without that file, a \\ separates")
        let windows = CoveragePathResolver(root: "C:\\ci\\checkout")
            .resolve(["src/foo.swift"], in: coverage(["C:\\ci\\checkout\\src\\foo.swift"]))
        XCTAssertEqual(windows.matches, [
            CoveragePathMatch(path: "src/foo.swift", coveragePaths: ["C:\\ci\\checkout\\src\\foo.swift"], kind: .root)
        ])
        let suffix = resolved(["src/foo.swift"], coverage: ["D:\\agent\\work\\src\\foo.swift"])
        XCTAssertEqual(suffix.match(for: "src/foo.swift")?.kind, .suffix)
    }

    /// A root's directory is a repository directory, which Git separates with `/` alone as it does changed files, so
    /// a directory that holds a `\` names the folder of that name and not a folder below another.
    func testARootDirectoryIsReadAsGitReadsARepositoryPath() {
        let root = CoverageRoot(prefix: "/build", directory: "src\\generated")
        let alone = resolved(["src\\generated/foo.swift"], coverage: ["/build/foo.swift"], roots: [root])
        XCTAssertEqual(alone.matches, [
            CoveragePathMatch(path: "src\\generated/foo.swift", coveragePaths: ["/build/foo.swift"], kind: .root)
        ])
        XCTAssertEqual(alone.diagnostics, [])

        let both = resolved(
            ["src\\generated/foo.swift", "src/generated/foo.swift"], coverage: ["/build/foo.swift"], roots: [root]
        )
        XCTAssertEqual(both.matches.map(\.path), ["src\\generated/foo.swift"])
        XCTAssertEqual(both.diagnostics.map(\.path), ["src/generated/foo.swift"])
        XCTAssertEqual(CoveragePathResolver(roots: [CoverageRoot(prefix: "/build", directory: "./")]).root, "/build")
        XCTAssertEqual(
            CoveragePathResolver(roots: [
                CoverageRoot(prefix: "/a", directory: "\\"),
                CoverageRoot(prefix: "/b", directory: "./")
            ]).root,
            "/b",
            "The directory \\ is the folder of that name, not the repository's root"
        )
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
