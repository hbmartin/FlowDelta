import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Which Cargo manifests and module files a comparison reads beside its changed Rust files, and how it proves that a
/// module file is missing from the working tree.
final class PR78RustContextTests: XCTestCase {
    /// A child module's alternate file whose directory does not exist is proven missing, whatever path leads to the
    /// repository: through a symbolic link, or through `/private` on macOS, where the real path differs.
    func testMissingAlternateModuleFileIsVerifiedThroughALinkedRepositoryPath() async throws {
        let repository = try TemporaryGitRepository()
        let root = "pkg/lib/entry.rs"
        let child = "pkg/lib/api.rs"
        try repository.write("""
        [package]
        name = "pkg"
        edition = "2021"
        [lib]
        name = "configured"
        path = "lib/entry.rs"
        """, to: "pkg/Cargo.toml")
        try repository.write("pub mod api;", to: root)
        try repository.write("pub fn hit() -> u8 { 1 }", to: child)
        try repository.commit("base")
        try repository.write("pub fn hit() -> u8 { 2 }", to: child)

        let links = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaLinks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: links) }
        let link = links.appendingPathComponent("repository")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repository.url)
        var locations = [repository.url, link]
        let privatePath = "/private" + repository.url.path
        if FileManager.default.fileExists(atPath: privatePath) {
            locations.append(URL(fileURLWithPath: privatePath, isDirectory: true))
        }

        let owner = RustModules.Module(crate: root, path: ["api"])
        for location in locations {
            let comparison = try await GitCLIRevisionProvider().comparison(
                repositoryURL: location, spec: RevisionSpec(base: .commit("HEAD"), target: .workingTree)
            )
            XCTAssertEqual(comparison.files.map(\.path), [child], location.path)
            for snapshot in [comparison.files.first?.old, comparison.files.first?.new] {
                let index = try RustModules.Index(snapshots: [XCTUnwrap(snapshot)])
                XCTAssertEqual(index.modules(at: child), [owner], location.path)
            }
        }
    }

    /// A module file behind a directory link that leads out of the repository is neither read nor called missing.
    func testModuleFileBehindALinkOutOfTheRepositoryIsNotRead() async throws {
        let repository = try TemporaryGitRepository()
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaOutside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("pub fn secret() {}".utf8).write(to: outside.appendingPathComponent("ext.rs"))
        try repository.write(
            "[package]\nname = \"pkg\"\nedition = \"2021\"\n[lib]\npath = \"src/lib.rs\"",
            to: "Cargo.toml"
        )
        try repository.write("pub mod api;\n#[path = \"linked/ext.rs\"] pub mod ext;", to: "src/lib.rs")
        try repository.write("pub fn hit() -> u8 { 1 }", to: "src/api.rs")
        try FileManager.default.createSymbolicLink(
            at: repository.url.appendingPathComponent("src/linked"), withDestinationURL: outside
        )
        try repository.commit("base")
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/usr/bin/git"), environment: nil)
        let plan = try await GitComparisonPlan.resolve(
            RevisionSpec(base: .commit("HEAD"), target: .workingTree), runner: runner, repositoryURL: repository.url
        )
        let changed = SourceSnapshot(
            path: "src/api.rs", revision: .workingTree, language: .rust, text: "pub fn hit() -> u8 { 2 }"
        )
        let contexts = try await plan.supplementalRustContext(
            in: [changed], source: plan.target, runner: runner, limit: 65536
        )
        let package = try XCTUnwrap(contexts["src"])
        XCTAssertEqual(package.descendants, ["src/lib.rs", "src/api.rs"])
        XCTAssertNil(package.context.modules["src/linked/ext.rs"])
    }

    private static let nestedLeaf = "crates/foo/lib/a/b/x.rs"
    private static let nestedChain = [
        "crates/foo/lib/entry.rs", "crates/foo/lib/a.rs", "crates/foo/lib/a/b.rs", nestedLeaf
    ]

    /// A repository whose root package has a configured binary and whose nested package has a configured library
    /// that declares a chain of modules down to the one file that changes.
    private func nestedCustomTargets(rootModules: Int) throws -> TemporaryGitRepository {
        let repository = try TemporaryGitRepository()
        try repository.write("""
        [package]
        name = "root"
        edition = "2021"
        [[bin]]
        name = "root"
        path = "src/main.rs"
        """, to: "Cargo.toml")
        let modules = (0 ..< rootModules).map { "m\($0)" }
        try repository.write(modules.map { "mod \($0);\n" }.joined() + "fn main() {}", to: "src/main.rs")
        for module in modules {
            try repository.write("pub fn \(module)() {}", to: "src/\(module).rs")
        }
        try repository.write("""
        [package]
        name = "foo"
        edition = "2021"
        [lib]
        name = "foo"
        path = "lib/entry.rs"
        """, to: "crates/foo/Cargo.toml")
        try repository.write("pub mod a;", to: "crates/foo/lib/entry.rs")
        try repository.write("pub mod b;", to: "crates/foo/lib/a.rs")
        try repository.write("pub mod x;", to: "crates/foo/lib/a/b.rs")
        try repository.write("pub fn hit() -> u8 { 1 }", to: Self.nestedLeaf)
        try repository.commit("base")
        try repository.write("pub fn hit() -> u8 { 2 }", to: Self.nestedLeaf)
        try repository.commit("leaf changed")
        return repository
    }

    /// A manifest none of whose configured targets could own a changed file is not walked: the root binary's
    /// directory does not hold the nested package's file.
    func testUnrelatedCustomTargetManifestIsNotWalked() async throws {
        let repository = try nestedCustomTargets(rootModules: 1)
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/usr/bin/git"), environment: nil)
        let plan = try await GitComparisonPlan.resolve(
            RevisionSpec(base: .commit("HEAD^"), target: .commit("HEAD")), runner: runner, repositoryURL: repository.url
        )
        let changed = SourceSnapshot(
            path: Self.nestedLeaf, revision: plan.target.identity, language: .rust, text: "pub fn hit() -> u8 { 2 }"
        )
        let contexts = try await plan.supplementalRustContext(
            in: [changed], source: plan.target, runner: runner, limit: 65536
        )
        XCTAssertNil(contexts["src"])
        XCTAssertEqual(contexts["crates/foo/src"]?.descendants, Set(Self.nestedChain))
    }

    /// An unrelated root binary that declares many modules cannot spend the text budget that the nested library's
    /// chain of modules needs.
    func testUnrelatedCustomTargetCannotCrowdOutANestedChain() async throws {
        let repository = try nestedCustomTargets(rootModules: 190)
        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        XCTAssertEqual(comparison.files.map(\.path), [Self.nestedLeaf])
        for snapshot in [comparison.files.first?.old, comparison.files.first?.new] {
            let index = try RustModules.Index(snapshots: [XCTUnwrap(snapshot)])
            XCTAssertEqual(index.modules(at: Self.nestedLeaf), [
                .init(crate: "crates/foo/lib/entry.rs", path: ["a", "b", "x"])
            ])
        }
    }

    /// A conventional package's configured binary outside its source directory owns none of the changed files
    /// there, so only the targets that could own them are walked.
    func testConventionalPackageWalksOnlyTargetsThatCouldOwnAChangedFile() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("""
        [package]
        name = "pkg"
        edition = "2021"
        [[bin]]
        name = "tool"
        path = "tools/main.rs"
        """, to: "pkg/Cargo.toml")
        try repository.write("mod helper;\nfn main() {}", to: "pkg/tools/main.rs")
        try repository.write("pub fn helper() {}", to: "pkg/tools/helper.rs")
        try repository.write("pub mod api;", to: "pkg/src/lib.rs")
        try repository.write("pub fn hit() -> u8 { 1 }", to: "pkg/src/api.rs")
        try repository.commit("base")
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/usr/bin/git"), environment: nil)
        let plan = try await GitComparisonPlan.resolve(
            RevisionSpec(base: .commit("HEAD"), target: .workingTree), runner: runner, repositoryURL: repository.url
        )
        let changed = SourceSnapshot(
            path: "pkg/src/api.rs", revision: .workingTree, language: .rust, text: "pub fn hit() -> u8 { 2 }"
        )
        let contexts = try await plan.supplementalRustContext(
            in: [changed], source: plan.target, runner: runner, limit: 65536
        )
        let package = try XCTUnwrap(contexts["pkg/src"])
        XCTAssertEqual(package.descendants, [])
        XCTAssertEqual(package.context.targetPackages?["pkg/tools/main.rs"], "pkg/src")
        XCTAssertEqual(
            RustModules.Index(snapshots: [changed.with(rustRevisionContext: package.context)])
                .modules(at: "pkg/src/api.rs"),
            [.init(crate: "pkg/src/lib.rs", path: ["api"])]
        )
    }

    private static let conventionalTargets: Set<String> = [
        "src/lib.rs", "src/main.rs", "src/bin/tool.rs", "tests/api.rs", "benches/perf.rs", "benches/other.rs",
        "examples/demo.rs"
    ]

    /// An edition inherited from the workspace is 2018 or later, so declaring one bench leaves every kind discovered,
    /// in the dotted and the inline-table form alike.
    func testInheritedEditionKeepsDiscoveringEveryTargetKind() {
        for edition in ["edition.workspace = true", "edition = { workspace = true }"] {
            let manifest = RustCargoManifest("""
            [package]
            name = "pkg"
            \(edition)
            [[bench]]
            name = "perf"
            """)
            XCTAssertEqual(manifest.targets(in: "src", files: Self.conventionalTargets), Self.conventionalTargets)
            XCTAssertEqual(manifest.libraryRoot(in: "src", files: Self.conventionalTargets), "src/lib.rs")
        }
    }

    /// In the 2015 edition a declared target turns off discovery of its own kind only, the library is discovered
    /// unless `autolib` says otherwise, and an explicit `auto*` key wins over the edition's default.
    func testEdition2015TurnsOffDiscoveryPerTargetKind() {
        let declared = RustCargoManifest("""
        [package]
        name = "pkg"
        [lib]
        proc-macro = true
        [[bench]]
        name = "perf"
        """)
        XCTAssertEqual(
            declared.targets(in: "src", files: Self.conventionalTargets),
            Self.conventionalTargets.subtracting(["benches/other.rs"])
        )

        let explicit = RustCargoManifest("""
        [package]
        name = "pkg"
        edition = "2015"
        autolib = false
        autobenches = true
        [[bench]]
        name = "perf"
        [[test]]
        name = "api"
        """)
        let files = Self.conventionalTargets.union(["tests/other.rs"])
        XCTAssertEqual(
            explicit.targets(in: "src", files: files),
            files.subtracting(["src/lib.rs", "tests/other.rs"])
        )
        XCTAssertNil(explicit.libraryRoot(in: "src", files: files))

        let modern = RustCargoManifest("[package]\nname = \"pkg\"\nedition = \"2018\"\n[[bench]]\nname = \"perf\"")
        XCTAssertEqual(modern.targets(in: "src", files: Self.conventionalTargets), Self.conventionalTargets)
    }

    /// Ancestor manifests inside a source directory cannot crowd out the module guesses asked about next, while those
    /// outside any source directory are all asked about.
    func testAncestorManifestsLeaveRoomForEveryModuleGuess() {
        let maximum = GitComparisonPlan.maximumRustContextPaths
        let changed = Set((0 ..< 500).map { String(format: "pkg/src/a%03d/b/x.rs", $0) })
        let guesses = GitComparisonPlan.rustModuleGuesses(for: changed)
        let directories = guesses.keys.sorted()
        XCTAssertEqual(directories, ["pkg/src"])
        let first = GitComparisonPlan.rustInitialContextPaths(for: changed, guesses: guesses)
        let modules = GitComparisonPlan.rustContextPaths(
            for: directories, guesses: guesses, excluding: changed.union(first)
        )
        XCTAssertEqual(modules.count, 2000)
        XCTAssertLessThanOrEqual(first.count + modules.count, maximum)
        XCTAssertEqual(Array(first.prefix(4)), ["pkg/src/lib.rs", "pkg/src/main.rs", "pkg/Cargo.toml", "Cargo.toml"])
        XCTAssertEqual(first.dropFirst(4).first, "pkg/src/a000/b/Cargo.toml")
        XCTAssertEqual(first.count, maximum - modules.count)
    }
}
