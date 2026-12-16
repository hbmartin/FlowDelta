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

    /// A prefix written with `\`, as the command line's `tools\checkout=vendor` keeps it, also leads a coverage
    /// path that separates the same folders with `/`, read as Git reads it. The root says where its files are, so
    /// `tools/checkout/src/foo.swift` is `vendor/src/foo.swift`, even when a changed file has the path as written.
    func testABackslashedPrefixLeadsAGitReadingThatSeparatesItsFoldersWithSlashes() {
        let key = "tools/checkout/src/foo.swift"
        let expected = [CoveragePathMatch(path: "vendor/src/foo.swift", coveragePaths: [key], kind: .root)]
        for matchesBySuffix in [true, false] {
            let resolver = CoveragePathResolver(
                roots: [CoverageRoot(prefix: "tools\\checkout", directory: "vendor", exclusive: true)],
                matchesBySuffix: matchesBySuffix
            )
            let context = "matchesBySuffix: \(matchesBySuffix)"

            let mapped = resolver.resolve(["vendor/src/foo.swift"], in: coverage([key]))
            XCTAssertEqual(mapped.matches, expected, context)
            XCTAssertEqual(mapped.diagnostics, [], context)

            let both = resolver.resolve([key, "vendor/src/foo.swift"], in: coverage([key]))
            XCTAssertEqual(both.matches, expected, context)
            XCTAssertNotNil(both.coverage(for: "vendor/src/foo.swift"), context)
            XCTAssertNil(both.coverage(for: key), context)
            XCTAssertEqual(both.diagnostics.map(\.path), [key], context)
            XCTAssertEqual(both.diagnostics.map(\.code), [.unmatchedFile], context)
        }
    }

    /// Of the roots that lead a path, the one whose prefix leads the most of its components wins, however its
    /// prefix separates them: `/ci\x=vendor` leads all of `/ci/x/src/foo.swift` that `/ci` leads and more, in
    /// either order, so the coverage is `vendor/src/foo.swift`'s and never `x/src/foo.swift`'s.
    func testALongerPrefixWrittenWithBackslashesWinsOverAShorterOne() {
        let key = "/ci/x/src/foo.swift"
        let expected = [CoveragePathMatch(path: "vendor/src/foo.swift", coveragePaths: [key], kind: .root)]
        let shorter = CoverageRoot(prefix: "/ci")
        let longer = CoverageRoot(prefix: "/ci\\x", directory: "vendor", exclusive: true)
        for roots in [[shorter, longer], [longer, shorter]] {
            let resolver = CoveragePathResolver(roots: roots)
            let context = "roots: \(roots.map(\.prefix))"

            let mapped = resolver.resolve(["vendor/src/foo.swift"], in: coverage([key]))
            XCTAssertEqual(mapped.matches, expected, context)
            XCTAssertEqual(mapped.diagnostics, [], context)

            let both = resolver.resolve(["x/src/foo.swift", "vendor/src/foo.swift"], in: coverage([key]))
            XCTAssertEqual(both.matches, expected, context)
            XCTAssertNil(both.coverage(for: "x/src/foo.swift"), context)
            XCTAssertEqual(both.diagnostics.map(\.path), ["x/src/foo.swift"], context)
            XCTAssertEqual(both.diagnostics.map(\.code), [.unmatchedFile], context)
        }
    }

    /// A coverage path whose Git reading may match a changed file by suffix stays as Git reads it, so it can match
    /// only as that reading does: `/ci/checkout/src/odd\name.swift` ends `src/odd\name.swift`, and its coverage is
    /// that file's and never the sibling `src/odd/name.swift`'s, which only the Windows reading ends.
    func testAGitReadingThatMayMatchBySuffixStaysAsGitReadsIt() {
        let key = "/ci/checkout/src/odd\\name.swift"
        let expected = [CoveragePathMatch(path: "src/odd\\name.swift", coveragePaths: [key], kind: .suffix)]
        let resolver = CoveragePathResolver()

        let alone = resolver.resolve(["src/odd\\name.swift"], in: coverage([key]))
        XCTAssertEqual(alone.matches, expected)
        XCTAssertEqual(alone.diagnostics, [])

        let both = resolver.resolve(["src/odd/name.swift", "src/odd\\name.swift"], in: coverage([key]))
        XCTAssertEqual(both.matches, expected)
        XCTAssertNil(both.coverage(for: "src/odd/name.swift"))
        XCTAssertEqual(both.diagnostics.map(\.path), ["src/odd/name.swift"])
        XCTAssertEqual(both.diagnostics.map(\.code), [.unmatchedFile])

        let shorter = resolver.resolve(
            ["ci/checkout/src/odd/name.swift", "ci/checkout/src/odd\\name.swift"],
            in: coverage(["checkout/src/odd\\name.swift"])
        )
        let longer = CoveragePathMatch(
            path: "ci/checkout/src/odd\\name.swift",
            coveragePaths: ["checkout/src/odd\\name.swift"],
            kind: .suffix
        )
        XCTAssertEqual(shorter.matches, [longer], "A Git reading that a changed file's path ends stays too")
        XCTAssertEqual(shorter.diagnostics.map(\.path), ["ci/checkout/src/odd/name.swift"])
    }

    /// A Git reading stays for suffix matching only where it can: under a root that says where its files are, the
    /// file it names matches nothing by suffix, so the Windows reading stands unless the Git reading names a file.
    func testAGitReadingUnderAnAuthoritativeRootStaysOnlyWhenItNamesAFile() {
        let resolution = CoveragePathResolver(roots: [CoverageRoot(prefix: "/ci", directory: "lib")]).resolve(
            ["lib/x/y/a/b.swift", "x\\y/a\\b.swift"],
            in: coverage(["/ci/x\\y/a\\b.swift"])
        )
        XCTAssertEqual(resolution.matches, [
            CoveragePathMatch(path: "lib/x/y/a/b.swift", coveragePaths: ["/ci/x\\y/a\\b.swift"], kind: .root)
        ])
        XCTAssertEqual(resolution.diagnostics.map(\.path), ["x\\y/a\\b.swift"])
    }

    /// A path a tool on Windows wrote, whose Git reading names no changed file and ends none, still matches by its
    /// Windows reading, whose components a `\` separates.
    func testAWindowsPathStillMatchesBySuffix() {
        let resolver = CoveragePathResolver()
        let windows = resolver.resolve(["src/foo.swift", "src\\odd.swift"], in: coverage(["C:\\ci\\src\\foo.swift"]))
        XCTAssertEqual(windows.matches, [
            CoveragePathMatch(path: "src/foo.swift", coveragePaths: ["C:\\ci\\src\\foo.swift"], kind: .suffix)
        ])

        let mixed = resolver.resolve(
            ["checkout/src/foo/bar.swift", "src/foo/bar.swift", "odd\\name.swift"],
            in: coverage(["C:\\ci\\checkout/src/foo/bar.swift"])
        )
        let deepest = CoveragePathMatch(
            path: "checkout/src/foo/bar.swift",
            coveragePaths: ["C:\\ci\\checkout/src/foo/bar.swift"],
            kind: .suffix
        )
        XCTAssertEqual(mixed.matches, [deepest], "The Windows reading shares the most with the file it ends")
    }

    /// A path that starts with a drive, such as `C:/` or `c:\`, is one a tool on Windows wrote, where `\` always
    /// separates, so it takes the Windows reading even where its Git reading ends, or under a root names, a changed
    /// file whose name holds a `\`: `C:/ci/repo/src/unit\foo.swift` is `src/unit/foo.swift`'s coverage. A path
    /// without a drive still stays as Git reads it.
    func testADriveQualifiedPathIsReadAsWindowsReadsIt() {
        let targets = ["src/unit/foo.swift", "src/unit\\foo.swift"]
        for key in ["C:/ci/repo/src/unit\\foo.swift", "c:\\ci\\repo/src/unit\\foo.swift"] {
            let resolution = CoveragePathResolver().resolve(targets, in: coverage([key]))
            XCTAssertEqual(
                resolution.matches,
                [CoveragePathMatch(path: "src/unit/foo.swift", coveragePaths: [key], kind: .suffix)],
                key
            )
            XCTAssertEqual(resolution.diagnostics.map(\.path), ["src/unit\\foo.swift"], key)
        }

        let key = "C:/ci/repo/src/unit\\foo.swift"
        let rooted = CoveragePathResolver(root: "C:/ci/repo").resolve(targets, in: coverage([key]))
        XCTAssertEqual(
            rooted.matches,
            [CoveragePathMatch(path: "src/unit/foo.swift", coveragePaths: [key], kind: .root)]
        )

        let posix = CoveragePathResolver().resolve(targets, in: coverage(["/ci/repo/src/unit\\foo.swift"]))
        XCTAssertEqual(posix.matches.map(\.path), ["src/unit\\foo.swift"], "Without a drive, the Git reading stays")

        let gitPath = "C:/ci/foo\\bar.swift"
        let exact = CoveragePathResolver(matchesBySuffix: false).resolve([gitPath], in: coverage([gitPath]))
        XCTAssertEqual(exact.matches.map(\.path), [gitPath], "A host that matched paths reads them as Git does")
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

    /// `/ci/repo\copy=a` and `/ci/repo/copy=b` both lead `/ci/repo/copy/file.swift` with three components, the first
    /// only once its prefix is split at `\`. The second's prefix leads the path as written, so it wins, in either
    /// order: the three hits are `b/file.swift`'s, and `a/file.swift` stays unmatched rather than taking them.
    func testAPrefixLeadingThePathAsWrittenWinsOverOneAsLongSplitAtBackslashes() {
        let key = "/ci/repo/copy/file.swift"
        let recorded = CoverageData(files: [
            FileCoverage(path: key, lines: [1, 2, 3].map { LineCoverage(line: $0, hits: 3) })
        ])
        let split = CoverageRoot(prefix: "/ci/repo\\copy", directory: "a", exclusive: true)
        let written = CoverageRoot(prefix: "/ci/repo/copy", directory: "b", exclusive: true)
        for roots in [[split, written], [written, split]] {
            for matchesBySuffix in [true, false] {
                let resolution = CoveragePathResolver(roots: roots, matchesBySuffix: matchesBySuffix)
                    .resolve(["a/file.swift", "b/file.swift"], in: recorded)
                let context = "roots: \(roots.map(\.prefix)), matchesBySuffix: \(matchesBySuffix)"

                XCTAssertEqual(
                    resolution.matches,
                    [CoveragePathMatch(path: "b/file.swift", coveragePaths: [key], kind: .root)],
                    context
                )
                XCTAssertEqual(resolution.coverage(for: "b/file.swift")?.lines.map(\.hits), [3, 3, 3], context)
                XCTAssertNil(resolution.coverage(for: "a/file.swift"), context)
                XCTAssertEqual(resolution.diagnostics.map(\.path), ["a/file.swift"], context)
                XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile], context)
            }
        }
    }

    /// `C:/ci/repo\copy=a` and `C:/ci/repo/copy=b` both lead `C:/ci/repo/copy/file.swift` with four components, the
    /// first only once its prefix is split at `\`. A path that starts with a drive takes the Windows reading, which
    /// ranked the two roots alike, so the first given won and `a/file.swift` took the hits. The second's prefix leads
    /// the path as written, with `/` alone, so it wins in either reading and in either order: the hits are
    /// `b/file.swift`'s, with or without suffix matching. It wins too for a path whose `\` the Windows reading
    /// splits after the prefix, so `C:/ci/repo/copy/src\file.swift` is `b/src/file.swift`'s coverage.
    func testADrivePathTakesTheRootThatLeadsItAsWritten() {
        let split = CoverageRoot(prefix: "C:/ci/repo\\copy", directory: "a", exclusive: true)
        let written = CoverageRoot(prefix: "C:/ci/repo/copy", directory: "b", exclusive: true)
        let cases = [
            ("C:/ci/repo/copy/file.swift", "file.swift", [true, false]),
            ("C:/ci/repo/copy/src\\file.swift", "src/file.swift", [true])
        ]
        for (key, file, suffixModes) in cases {
            let recorded = CoverageData(files: [
                FileCoverage(path: key, lines: [1, 2].map { LineCoverage(line: $0, hits: 5) })
            ])
            for roots in [[split, written], [written, split]] {
                for matchesBySuffix in suffixModes {
                    let resolution = CoveragePathResolver(roots: roots, matchesBySuffix: matchesBySuffix)
                        .resolve(["a/\(file)", "b/\(file)"], in: recorded)
                    let context = "\(key), roots: \(roots.map(\.prefix)), matchesBySuffix: \(matchesBySuffix)"

                    XCTAssertEqual(
                        resolution.matches,
                        [CoveragePathMatch(path: "b/\(file)", coveragePaths: [key], kind: .root)],
                        context
                    )
                    XCTAssertEqual(resolution.coverage(for: "b/\(file)")?.lines.map(\.hits), [5, 5], context)
                    XCTAssertNil(resolution.coverage(for: "a/\(file)"), context)
                    XCTAssertEqual(resolution.diagnostics.map(\.path), ["a/\(file)"], context)
                    XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile], context)
                }
            }
        }
    }

    /// Under `/ci/repo\copy=a` and `/ci/repo/copy=b`, the second leads `/ci/repo/copy/file.swift` as written and
    /// places it at `b/file.swift`. When only `a/file.swift` changed, that is no changed file, so the path was read
    /// again as Windows reads it, which ranked the roots alike and, with `a` first, gave the hits to `a/file.swift`.
    /// A path without a `\` names the same components either way, so the root that leads it as written keeps it:
    /// `a/file.swift` stays unmatched, in either order, with or without suffix matching, and so it does under the
    /// drive path `C:/ci/repo/copy/file.swift`.
    func testAPathThatReadsTheSameEitherWayKeepsTheRootThatLeadsItAsWritten() {
        for (prefix, key) in [("/ci/repo", "/ci/repo/copy/file.swift"), ("C:/ci/repo", "C:/ci/repo/copy/file.swift")] {
            let split = CoverageRoot(prefix: prefix + "\\copy", directory: "a", exclusive: true)
            let written = CoverageRoot(prefix: prefix + "/copy", directory: "b", exclusive: true)
            for roots in [[split, written], [written, split]] {
                for matchesBySuffix in [true, false] {
                    let resolution = CoveragePathResolver(roots: roots, matchesBySuffix: matchesBySuffix)
                        .resolve(["a/file.swift"], in: coverage([key]))
                    let context = "roots: \(roots.map(\.prefix)), matchesBySuffix: \(matchesBySuffix)"

                    XCTAssertEqual(resolution.matches, [], context)
                    XCTAssertNil(resolution.coverage(for: "a/file.swift"), context)
                    XCTAssertEqual(resolution.diagnostics.map(\.path), ["a/file.swift"], context)
                    XCTAssertEqual(resolution.diagnostics.map(\.code), [.unmatchedFile], context)
                }
            }
        }
    }
}
