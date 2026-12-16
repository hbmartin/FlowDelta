import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

final class GitRevisionSpecProviderTests: XCTestCase {
    func testUnchangedScriptBarrelsAreFollowedInTheIndexAndWorkingTree() async throws {
        let repository = try TemporaryGitRepository()
        let caller = "app.ts"
        let header = "import { Frame } from './api';\n"
        try repository.write(header + "export const value = 1;\n", to: caller)
        try repository.write("export * from './types';\n", to: "api/index.ts")
        try repository.write("export * from './index';\nexport { Frame } from '../frame';\n", to: "api/types.ts")
        try repository.write("export interface Frame { width: number }\n", to: "frame.ts")
        try repository.commit("base")
        try repository.write(header + "export const value = 2;\n", to: caller)
        try repository.git(["add", caller])
        try repository.write(header + "export const value = 3;\n", to: caller)

        let provider = GitCLIRevisionProvider()
        let staged = try await provider.comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .index)
        )
        let unstaged = try await provider.comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .index, target: .workingTree)
        )

        XCTAssertEqual(staged.files.map(\.path), [caller])
        XCTAssertEqual(unstaged.files.map(\.path), [caller])
        let snapshots = [staged.files.first?.new, unstaged.files.first?.old, unstaged.files.first?.new]
        for snapshot in snapshots {
            let reexports = try XCTUnwrap(snapshot?.scriptModuleReexports)
            XCTAssertEqual(Set(reexports.keys), ["api/index.ts", "api/types.ts"])
            XCTAssertEqual(reexports["api/index.ts"]?.map(\.module), ["./types"])
            XCTAssertEqual(reexports["api/types.ts"]?.map(\.module), ["./index", "../frame"])
            XCTAssertEqual(reexports["api/types.ts"]?.last?.names, ["Frame": "Frame"])
        }
    }

    func testRootBarrelsRecordExplicitNamesOnBothSidesWithoutChangingTheirSnapshots() async throws {
        let repository = try TemporaryGitRepository()
        let header = "import { Value } from './';\n"
        try repository.write(header + "export const count = 1;\n", to: "use.ts")
        try repository.write("export interface Value {}\nexport * from './other';\n", to: "index.ts")
        try repository.write("export interface Value { name: string }", to: "other.ts")
        try repository.commit("base")
        try repository.write(header + "export const count = 2;\n", to: "use.ts")
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        XCTAssertEqual(comparison.files.map(\.path), ["use.ts"])
        let file = try XCTUnwrap(comparison.files.first)
        for snapshot in try [XCTUnwrap(file.old), XCTUnwrap(file.new)] {
            XCTAssertEqual(snapshot.scriptModuleReexports?["index.ts"]?.map(\.module), ["./other"])
            XCTAssertEqual(snapshot.scriptModuleExplicitExports?["index.ts"], ["Value"])
            let data = try JSONEncoder().encode(snapshot)
            XCTAssertEqual(try JSONDecoder().decode(SourceSnapshot.self, from: data), snapshot)
        }
    }

    func testUnchangedBarrelTraversesAnImportedAliasAndRoundTripsItsExportMetadata() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("""
        import { Actual as Imported } from './impl';
        export { Imported as Public };
        export * from './other';
        """, to: "barrel.ts")
        try repository.write("export { Actual } from './types';", to: "impl.ts")
        try repository.write("export class Actual {}", to: "types.ts")
        try repository.write("export class Public {}", to: "other.ts")
        try repository.write("export const unused = 0;", to: "app.ts")
        try repository.commit("base")
        try repository.write("import { Public } from './barrel';", to: "app.ts")
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD^"), target: .commit("HEAD"))
        )
        XCTAssertEqual(comparison.files.map(\.path), ["app.ts"])
        let snapshot = try XCTUnwrap(comparison.files.first?.new)
        let routes = try XCTUnwrap(snapshot.scriptModuleReexports)
        XCTAssertEqual(routes["barrel.ts"]?.first(where: { $0.module == "./impl" })?.names, ["Public": "Actual"])
        XCTAssertEqual(routes["impl.ts"]?.first?.module, "./types")
        XCTAssertEqual(snapshot.scriptModuleExplicitExports?["barrel.ts"], ["Public"])
        XCTAssertEqual(snapshot.scriptModuleLocalExports?["barrel.ts"], [:])

        let decoded = try JSONDecoder().decode(SourceSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
        let legacy = snapshot.with(
            scriptModuleReexports: routes,
            scriptModuleExplicitExports: ["barrel.ts": ["Public"]]
        )
        let legacyDecoded = try JSONDecoder().decode(SourceSnapshot.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(legacyDecoded, legacy)
        XCTAssertNil(legacyDecoded.scriptModuleLocalExports)
        XCTAssertNotEqual(legacyDecoded, snapshot)
    }

    func testSupplementalScriptLookupFailureKeepsTheChangedSourceComparison() async throws {
        let repository = try TemporaryGitRepository()
        let path = "app.ts"
        let header = "import { Value } from './barrel';\n"
        let original = header + "export const value: Value = { count: 1 };\n"
        let updated = header + "export const value: Value = { count: 2 };\n"
        try repository.write(original, to: path)
        try repository.write("export { Value } from './model';\n", to: "barrel.ts")
        try repository.write("export interface Value { count: number }\n", to: "model.ts")
        try repository.commit("base")
        try repository.write(updated, to: path)
        try repository.git(["add", path])
        let executable = try repository.executable(named: "git-helper", script: """
        #!/bin/sh
        if [ "$3" = "cat-file" ] && [ "$4" = "--batch-check" ]; then
            exit 9
        fi
        exec /usr/bin/git "$@"
        """)
        let result = try await GitCLIRevisionProvider(executableURL: executable).comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .index)
        )

        XCTAssertEqual(result.files.map(\.path), [path])
        XCTAssertEqual(result.files.first?.old?.text, original)
        XCTAssertEqual(result.files.first?.new?.text, updated)
        XCTAssertNil(result.files.first?.old?.scriptModuleReexports)
        XCTAssertNil(result.files.first?.new?.scriptModuleReexports)
    }

    func testGoPackageIdentityComesFromTheNearestManifestOnEachSide() async throws {
        let repository = try TemporaryGitRepository()
        let path = "nested/pkg/file.go"
        try repository.write("module example.org/root\n", to: "go.mod")
        try repository.write("module example.org/base\n", to: "nested/go.mod")
        try repository.write("package pkg\nconst value = 1\n", to: path)
        try repository.commit("base")
        try repository.write("module example.org/head\n", to: "nested/go.mod")
        try repository.write("package pkg\nconst value = 2\n", to: path)
        try repository.commit("target")
        try repository.write("module example.org/index\n", to: "nested/go.mod")
        try repository.write("package pkg\nconst value = 3\n", to: path)
        try repository.git(["add", "nested"])
        try repository.remove("nested/go.mod")
        try repository.write("package pkg\nconst value = 4\n", to: path)

        let provider = GitCLIRevisionProvider()
        let committed = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let live = try await provider.comparison(
            repositoryURL: repository.url, spec: RevisionSpec(base: .index, target: .workingTree)
        )

        XCTAssertEqual(committed.files.first?.old?.goPackageImportPath, "example.org/base/pkg")
        XCTAssertEqual(committed.files.first?.new?.goPackageImportPath, "example.org/head/pkg")
        XCTAssertEqual(live.files.map(\.path), [path])
        XCTAssertEqual(live.files.first?.old?.goPackageImportPath, "example.org/index/pkg")
        XCTAssertEqual(live.files.first?.new?.goPackageImportPath, "example.org/root/nested/pkg")
    }

    /// go.mod is read as the Go command reads it, and the nearest go.mod owns a package even when Go refuses its
    /// module directive.
    func testGoModuleBlocksAndRefusedManifestsAreReadAsGoReadsThem() async throws {
        let repository = try TemporaryGitRepository()
        let block = "pkg/file.go"
        let refused = "refused/inner/file.go"
        try repository.write("module (\n\texample.com/block\n)\n", to: "go.mod")
        try repository.write("module `example.com/raw`\n", to: "refused/go.mod")
        try repository.write("package pkg\nconst value = 1\n", to: block)
        try repository.write("package inner\nconst value = 1\n", to: refused)
        try repository.commit("base")
        try repository.write("package pkg\nconst value = 2\n", to: block)
        try repository.write("package inner\nconst value = 2\n", to: refused)
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )

        XCTAssertEqual(comparison.files.map(\.path), [block, refused])
        XCTAssertEqual(comparison.files[0].old?.goPackageImportPath, "example.com/block/pkg")
        XCTAssertEqual(comparison.files[0].new?.goPackageImportPath, "example.com/block/pkg")
        XCTAssertNil(comparison.files[1].old?.goPackageImportPath)
        XCTAssertNil(comparison.files[1].new?.goPackageImportPath)
    }

    func testStagedTypeChangeUsesOnlyTheRegularSourceSide() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("func value() {}\n", to: "Value.swift")
        try repository.commit("base")
        try repository.remove("Value.swift")
        try FileManager.default.createSymbolicLink(
            at: repository.url.appendingPathComponent("Value.swift"),
            withDestinationURL: URL(fileURLWithPath: "Renamed.swift", relativeTo: repository.url)
        )
        try repository.git(["add", "Value.swift"])
        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, spec: RevisionSpec(base: .commit("HEAD"), target: .index)
        )
        XCTAssertEqual(comparison.files.count, 1)
        XCTAssertEqual(comparison.files.first?.old?.text, "func value() {}\n")
        XCTAssertNil(comparison.files.first?.new)
    }

    func testAnUnmergedIndexIsAnErrorForLiveComparisons() async throws {
        let repository = try TemporaryGitRepository()
        let path = "Merge Me.swift"
        try repository.write("let value = 0\n", to: path)
        try repository.commit("base")
        let base = try repository.objectID("HEAD")
        try repository.git(["checkout", "-qb", "other"])
        try repository.write("let value = 1\n", to: path)
        try repository.commit("other")
        try repository.git(["checkout", "-qb", "current", base])
        try repository.write("let value = 2\n", to: path)
        try repository.commit("current")
        XCTAssertThrowsError(try repository.gitData(["merge", "--no-edit", "other"]))

        let provider = GitCLIRevisionProvider()
        for spec in try [
            RevisionSpec(base: .commit("HEAD"), target: .index),
            RevisionSpec(base: .index, target: .workingTree),
            RevisionSpec(base: .commit("HEAD"), target: .workingTree)
        ] {
            do {
                _ = try await provider.comparison(repositoryURL: repository.url, spec: spec)
                XCTFail("Expected unmerged index error")
            } catch let error as UnmergedIndexError {
                XCTAssertEqual(error.paths, [path])
            }
        }
        let committed = try await provider.comparison(repositoryURL: repository.url, base: base, target: "HEAD")
        XCTAssertEqual(committed.files.map(\.path), [path])
    }

    func testLegacyCommitAPIProducesIdenticalComparison() async throws {
        let repository = try TemporaryGitRepository()
        for index in 0 ..< 12 {
            try repository.write(
                "func f\(index)() -> Int {\n    return 0\n}\n",
                to: "Sources/Module \(index)/F\(index).swift"
            )
        }
        try repository.write("func value() -> Int {\n    return 1\n}\n", to: "Sources/Value.swift")
        try repository.write("func deleted() {}\n", to: "Sources/Delete Me.swift")
        try repository.write("not analyzed\n", to: "README.txt")
        try repository.commit("base")
        for index in 0 ..< 12 {
            let text = "func f\(index)() -> Int {\n    return \(index + 1)\n}\n"
            try repository.write(text, to: "Sources/Module \(index)/F\(index).swift")
        }
        try repository.move("Sources/Value.swift", to: "Sources/Renamed Value.swift")
        try repository.write("func value() -> Int {\n    return 2\n}\n", to: "Sources/Renamed Value.swift")
        try repository.remove("Sources/Delete Me.swift")
        try repository.write("func added() {}\n", to: "Sources/Added.swift")
        try repository.write("changed\n", to: "README.txt")
        try repository.commit("target")

        let provider = GitCLIRevisionProvider()
        let legacy = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let spec = try await provider.comparison(repositoryURL: repository.url, spec: .commits("HEAD^", "HEAD"))
        // Hosts that hold the provider as a protocol reach it through the protocols' default limits.
        let existential: any RevisionSpecProvider = provider
        let viaRevisionProvider = try await existential.comparison(
            repositoryURL: repository.url,
            base: "HEAD^",
            target: "HEAD"
        )
        let viaSpecProvider = try await existential.comparison(
            repositoryURL: repository.url,
            spec: .commits("HEAD^", "HEAD")
        )

        XCTAssertEqual(legacy.files.count, 15)
        XCTAssertEqual(spec, legacy)
        XCTAssertEqual(viaRevisionProvider, legacy)
        XCTAssertEqual(viaSpecProvider, legacy)
        XCTAssertEqual(legacy, try repository.nameStatusComparison(base: "HEAD^", target: "HEAD"))
    }

    func testStagedComparisonReadsIndexBlobs() async throws {
        let repository = try TemporaryGitRepository.withStagedUnstagedAndUntrackedChanges()
        let head = try repository.objectID("HEAD")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .index)
        )

        XCTAssertEqual(comparison.base.value, head)
        XCTAssertEqual(comparison.target, .index)
        assertPathsAreUnique(comparison)
        XCTAssertEqual(comparison.files.map(\.path), ["Gone.swift", "Staged.swift", "Value.swift"])
        let value = try XCTUnwrap(comparison.files.last)
        XCTAssertEqual(
            value.old,
            SourceSnapshot(
                path: "Value.swift",
                revision: RevisionIdentity(head),
                language: .swift,
                text: "// v1\n"
            )
        )
        XCTAssertEqual(value.new, SourceSnapshot(
            path: "Value.swift",
            revision: .index,
            language: .swift,
            text: "// v2\n"
        ))
        XCTAssertEqual(value.unifiedDiff, try repository.git(["diff", "-U0", "--no-color", "--cached", "HEAD"]
                + ["--", "Value.swift"]))
        XCTAssertTrue(value.unifiedDiff?.contains("+// v2") == true)
        XCTAssertNil(comparison.files[0].new)
        XCTAssertEqual(comparison.files[0].old?.text, "// gone\n")
        XCTAssertNil(comparison.files[1].old)
        XCTAssertEqual(comparison.files[1].new?.text, "// staged\n")
        XCTAssertEqual(comparison.files[1].new?.revision, .index)
    }

    func testUnstagedComparisonReadsWorkingTreeFiles() async throws {
        let repository = try TemporaryGitRepository.withStagedUnstagedAndUntrackedChanges()

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .index, target: .workingTree)
        )

        XCTAssertEqual(comparison.base, .index)
        XCTAssertEqual(comparison.target, .workingTree)
        assertPathsAreUnique(comparison)
        XCTAssertEqual(comparison.files.map(\.path), ["Link.swift", "Removed.swift", "Value.swift"])
        let value = try XCTUnwrap(comparison.files.last)
        XCTAssertEqual(value.old?.text, "// v2\n")
        XCTAssertEqual(value.old?.revision, .index)
        XCTAssertEqual(value.new?.text, "// v3\n")
        XCTAssertEqual(value.new?.revision, .workingTree)
        XCTAssertEqual(value.unifiedDiff, try repository.git(["diff", "-U0", "--no-color", "--", "Value.swift"]))
        let link = comparison.files[0]
        XCTAssertEqual(link.old?.text, "Value.swift", "A symbolic link's text is its target, as Git stores it")
        XCTAssertEqual(link.new?.text, "Other.swift")
        XCTAssertEqual(comparison.files[1].old?.text, "// removed\n")
        XCTAssertNil(comparison.files[1].new)
    }

    func testWorktreeFromHeadIncludesStagedUnstagedAndUntracked() async throws {
        let repository = try TemporaryGitRepository.withStagedUnstagedAndUntrackedChanges()

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            spec: RevisionSpec(base: .commit("HEAD"), target: .workingTree)
        )

        XCTAssertEqual(comparison.target, .workingTree)
        assertPathsAreUnique(comparison)
        XCTAssertEqual(comparison.files.map(\.path), [
            "Gone.swift", "Link.swift", "Nested/Deep Untracked.swift", "Removed.swift", "Staged.swift",
            "Untracked.swift", "Value.swift"
        ])
        let value = try XCTUnwrap(comparison.files.last)
        XCTAssertEqual(value.old?.text, "// v1\n")
        XCTAssertEqual(value.new?.text, "// v3\n")
        XCTAssertEqual(value.new?.revision, .workingTree)
        XCTAssertEqual(
            value.unifiedDiff,
            try repository.git(["diff", "-U0", "--no-color", "HEAD", "--", "Value.swift"])
        )
        let staged = try XCTUnwrap(comparison.files.first { $0.path == "Staged.swift" })
        XCTAssertNil(staged.old)
        XCTAssertEqual(staged.new?.revision, .workingTree)
        let untracked = try XCTUnwrap(comparison.files.first { $0.path == "Untracked.swift" })
        XCTAssertNil(untracked.old)
        XCTAssertEqual(untracked.new, SourceSnapshot(
            path: "Untracked.swift",
            revision: .workingTree,
            language: .swift,
            text: "// untracked\n"
        ))
        let diff = try XCTUnwrap(untracked.unifiedDiff)
        XCTAssertTrue(diff.contains("+++ b/Untracked.swift"), diff)
        XCTAssertTrue(diff.contains("@@ -0,0 +1 @@\n+// untracked\n"), diff)
    }

    func testThreeDotRangeResolvesMergeBase() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// shared\n", to: "Shared.swift")
        try repository.commit("base")
        let base = try repository.objectID("HEAD")
        try repository.git(["branch", "feature"])
        try repository.write("// trunk\n", to: "Trunk.swift")
        try repository.commit("trunk")
        try repository.git(["branch", "trunk"])
        try repository.git(["checkout", "-q", "feature"])
        try repository.write("// feature\n", to: "Feature.swift")
        try repository.commit("feature")
        let feature = try repository.objectID("HEAD")
        let provider = GitCLIRevisionProvider()

        let mergeBase = try await provider.mergeBase(repositoryURL: repository.url, "trunk", "feature")
        let threeDot = try await provider.comparison(
            repositoryURL: repository.url,
            spec: XCTUnwrap(RevisionSpec.parseRange("trunk...feature"))
        )
        let twoDot = try await provider.comparison(
            repositoryURL: repository.url,
            spec: XCTUnwrap(RevisionSpec.parseRange("trunk..feature"))
        )

        XCTAssertEqual(mergeBase, base)
        XCTAssertEqual(threeDot.base.value, base)
        XCTAssertEqual(threeDot.target.value, feature)
        XCTAssertEqual(threeDot.files.map(\.path), ["Feature.swift"])
        XCTAssertEqual(twoDot.files.map(\.path), ["Feature.swift", "Trunk.swift"])
        do {
            _ = try await provider.mergeBase(repositoryURL: repository.url, "trunk", "missing")
            XCTFail("Expected an unknown revision to fail")
        } catch let GitRevisionProviderError.gitFailed(arguments, _, _) {
            XCTAssertTrue(arguments.contains("missing^{commit}"))
        }
    }

    func testThreeDotRangeWithoutCommonAncestorIsReported() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// trunk\n", to: "Trunk.swift")
        try repository.commit("trunk")
        try repository.git(["branch", "trunk"])
        try repository.git(["checkout", "-q", "--orphan", "orphan"])
        try repository.commit("orphan")

        do {
            _ = try await GitCLIRevisionProvider().comparison(
                repositoryURL: repository.url,
                spec: XCTUnwrap(RevisionSpec.parseRange("trunk...orphan"))
            )
            XCTFail("Expected unrelated histories to fail")
        } catch let error as GitRevisionProviderError {
            XCTAssertEqual(error, .noMergeBase(first: "trunk", second: "orphan"))
        }
    }

    func testDashPrefixedRevisionIsNotAnOption() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// base\n", to: "Value.swift")
        try repository.commit("base")
        try repository.write("// target\n", to: "Value.swift")
        try repository.commit("target")
        try repository.git(["update-ref", "refs/heads/-dash", "HEAD^"])
        let provider = GitCLIRevisionProvider()

        let comparison = try await provider.comparison(repositoryURL: repository.url, base: "-dash", target: "HEAD")

        XCTAssertEqual(comparison.base.value, try repository.objectID("HEAD^"))
        let output = repository.url.appendingPathComponent("option-output")
        do {
            _ = try await provider.comparison(
                repositoryURL: repository.url,
                base: "--output=\(output.path)",
                target: "HEAD"
            )
            XCTFail("Expected an option-like revision to be looked up and fail")
        } catch let GitRevisionProviderError.gitFailed(arguments, status, _) {
            XCTAssertEqual(Array(arguments.prefix(3)), ["rev-parse", "--verify", "--end-of-options"])
            XCTAssertNotEqual(status, 0)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testGitlinksAreSkipped() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("// base\n", to: "Value.swift")
        try repository.commit("base")
        let base = try repository.objectID("HEAD")
        try repository.write("// target\n", to: "Value.swift")
        try repository.git(["add", "Value.swift"])
        try repository.git(["update-index", "--add", "--cacheinfo", "160000,\(base),Module.swift"])
        try repository.git(["commit", "-q", "-m", "gitlink"])

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url,
            base: "HEAD^",
            target: "HEAD"
        )

        assertPathsAreUnique(comparison)
        XCTAssertEqual(comparison.files.map(\.path), ["Value.swift"])
    }

    func testDiscoverExecutablePrefersEnvironment() throws {
        let repository = try TemporaryGitRepository()
        let withGit = repository.url.appendingPathComponent("with-git", isDirectory: true)
        let withoutGit = repository.url.appendingPathComponent("without-git", isDirectory: true)
        let directoryGit = repository.url.appendingPathComponent("directory-git", isDirectory: true)
        try FileManager.default.createDirectory(at: withGit, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: withoutGit, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: directoryGit.appendingPathComponent("git", isDirectory: true),
            withIntermediateDirectories: true
        )
        _ = try repository.executable(named: "with-git/git", script: "#!/bin/sh\n")
        try Data("#!/bin/sh\n".utf8).write(to: withoutGit.appendingPathComponent("git"))
        let path = ["relative", "", withoutGit.path, directoryGit.path, withGit.path].joined(separator: ":")

        XCTAssertEqual(
            GitCLIRevisionProvider.discoverExecutable(environment: ["FLOWDELTA_GIT": "/opt/git/bin/git", "PATH": path]),
            URL(fileURLWithPath: "/opt/git/bin/git")
        )
        XCTAssertEqual(
            GitCLIRevisionProvider.discoverExecutable(environment: ["FLOWDELTA_GIT": "", "PATH": path]).path,
            withGit.appendingPathComponent("git").path
        )
        XCTAssertEqual(
            GitCLIRevisionProvider.discoverExecutable(environment: ["PATH": withoutGit.path]),
            URL(fileURLWithPath: "/usr/bin/git")
        )
        XCTAssertEqual(
            GitCLIRevisionProvider.discoverExecutable(environment: [:]),
            URL(fileURLWithPath: "/usr/bin/git")
        )
        let discovered = GitCLIRevisionProvider(environment: ["PATH": path])
        XCTAssertEqual(discovered.executableURL.path, withGit.appendingPathComponent("git").path)
        XCTAssertEqual(GitCLIRevisionProvider().executableURL, URL(fileURLWithPath: "/usr/bin/git"))
    }
}

extension TemporaryGitRepository {
    /// A repository whose index and working tree both differ from `HEAD`.
    ///
    /// `HEAD` has Value.swift (`v1`), Gone.swift, Removed.swift and Link.swift, a symbolic link to Value.swift. The
    /// index stages Value.swift `v2`, a new Staged.swift and the removal of Gone.swift. The working tree then changes
    /// Value.swift to `v3`, points Link.swift at Other.swift, deletes Removed.swift and adds untracked files, one of
    /// them ignored and one not a source file.
    static func withStagedUnstagedAndUntrackedChanges() throws -> TemporaryGitRepository {
        let repository = try TemporaryGitRepository()
        try repository.write("// v1\n", to: "Value.swift")
        try repository.write("// gone\n", to: "Gone.swift")
        try repository.write("// removed\n", to: "Removed.swift")
        try repository.write("Ignored.swift\n", to: ".gitignore")
        try FileManager.default.createSymbolicLink(
            atPath: repository.url.appendingPathComponent("Link.swift").path,
            withDestinationPath: "Value.swift"
        )
        try repository.commit("base")
        try repository.write("// v2\n", to: "Value.swift")
        try repository.write("// staged\n", to: "Staged.swift")
        try repository.remove("Gone.swift")
        try repository.git(["add", "-A"])
        try repository.write("// v3\n", to: "Value.swift")
        try repository.remove("Link.swift")
        try FileManager.default.createSymbolicLink(
            atPath: repository.url.appendingPathComponent("Link.swift").path,
            withDestinationPath: "Other.swift"
        )
        try repository.remove("Removed.swift")
        try repository.write("// untracked\n", to: "Untracked.swift")
        try repository.write("// deep\n", to: "Nested/Deep Untracked.swift")
        try repository.write("// ignored\n", to: "Ignored.swift")
        try repository.write("notes\n", to: "notes.txt")
        return repository
    }

    /// The comparison the provider built before it read `--raw` changes and batched blobs: `--name-status` changes,
    /// one `git show` per side and one `git diff -U0` per file. A renamed file's diff leaves out the directories of
    /// its names, as the provider's does, so the paths pair as the change list pairs them.
    func nameStatusComparison(base: String, target: String) throws -> RevisionComparison {
        let baseID = try objectID("\(base)^{commit}")
        let targetID = try objectID("\(target)^{commit}")
        let fields = try gitData(
            ["diff", "--name-status", "-z", "--find-renames", "--diff-filter=ACDMR", baseID, targetID, "--"]
        ).split(separator: 0).map { try XCTUnwrap(String(bytes: $0, encoding: .utf8)) }
        var files: [FileComparison] = []
        var index = 0
        while index < fields.count {
            let status = fields[index]
            let renamed = status.hasPrefix("R")
            let oldPath = status == "A" ? nil : fields[index + 1]
            let newPath = status == "D" ? nil : fields[index + (renamed ? 2 : 1)]
            index += renamed ? 3 : 2
            let old = try oldPath.flatMap { try snapshot(path: $0, revision: baseID) }
            let new = try newPath.flatMap { try snapshot(path: $0, revision: targetID) }
            guard old != nil || new != nil else { continue }
            let paths = Array(Set([oldPath, newPath].compactMap(\.self))).sorted()
            let pathspecs = if renamed, let oldPath, let newPath {
                [oldPath, newPath].map { ":(literal)\($0)" } + [oldPath, newPath].map { ":(exclude,literal)\($0)/" }
            } else {
                paths
            }
            let diff = try git(["diff", "-U0", "--no-color", "--find-renames", baseID, targetID, "--"] + pathspecs)
            files.append(FileComparison(old: old, new: new, unifiedDiff: diff))
        }
        return RevisionComparison(base: RevisionIdentity(baseID), target: RevisionIdentity(targetID), files: files)
    }

    private func snapshot(path: String, revision: String) throws -> SourceSnapshot? {
        guard let language = SourceLanguage(path: path) else { return nil }
        let text = try XCTUnwrap(String(data: gitData(["show", "\(revision):\(path)"]), encoding: .utf8))
        return SourceSnapshot(path: path, revision: RevisionIdentity(revision), language: language, text: text)
    }
}
