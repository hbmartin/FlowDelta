import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// The unchanged Cargo manifests, crate roots and module files that a comparison reads beside its changed Rust files.
final class PR73RustContextTests: XCTestCase {
    private static let late = "zz/src/api.rs"

    /// Many packages with deep module paths ask for more files than a comparison reads. Each package's manifest and
    /// crate root come before any module guess, so the package that sorts last still learns its library's name and
    /// which root declares its changed module, from commits and from the working tree alike.
    func testEveryChangedPackageKeepsItsManifestAndCrateRoot() async throws {
        let repository = try TemporaryGitRepository()
        let packages = (0 ..< 16).map { String(format: "p%02d", $0) }
        func writeChanged(_ value: Int) throws {
            for package in packages {
                try repository.write(
                    "pub fn leaf() -> usize { \(value) }\n", to: "\(package)/src/a/b/c/d/e/f/leaf.rs"
                )
            }
            try repository.write("pub fn hit() -> usize { \(value) }\n", to: Self.late)
        }
        try repository.write("[package]\nname = \"late-lib\"\n", to: "zz/Cargo.toml")
        try repository.write("pub mod api;\n", to: "zz/src/lib.rs")
        try repository.write("pub mod a;\n", to: "p00/src/lib.rs")
        try repository.write("pub mod b;\n", to: "p00/src/a/mod.rs")
        try writeChanged(1)
        try repository.commit("base")
        try writeChanged(2)
        try repository.commit("target")
        try writeChanged(3)

        let provider = GitCLIRevisionProvider()
        let commits = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let working = try await provider.comparison(
            repositoryURL: repository.url, spec: RevisionSpec(base: .commit("HEAD"), target: .workingTree)
        )
        for comparison in [commits, working] {
            XCTAssertEqual(comparison.files.count, packages.count + 1)
            let file = try XCTUnwrap(comparison.files.first { $0.path == Self.late })
            for snapshot in [file.old, file.new] {
                let index = try RustModules.Index(snapshots: [XCTUnwrap(snapshot)])
                XCTAssertEqual(index.modules(at: Self.late), [.init(crate: "zz/src/lib.rs", path: ["api"])])
                XCTAssertEqual(index.externalCrates["late_lib"], ["zz/src/lib.rs"])
            }
            // Module guesses are still read once every root is, nearest the root first.
            let first = try XCTUnwrap(comparison.files.first { $0.path.hasPrefix("p00/") }?.new)
            XCTAssertTrue(RustModules.Index(snapshots: [first]).declaresModule(
                .init(crate: "p00/src/lib.rs", path: ["a", "b"])
            ))
        }
    }

    /// Each package's roots and manifest precede module guesses. Changed files and duplicates are skipped.
    func testContextPathsPutManifestsAndRootsBeforeModuleGuessesInTurns() {
        let paths = GitComparisonPlan.rustContextPaths(
            for: ["a/src", "src", "z/src"],
            guesses: [
                "a/src": ["a/src/x/y.rs", "a/src/x/y/mod.rs", "a/src/x.rs", "a/src/x/mod.rs"],
                "z/src": ["z/src/m.rs", "z/src/m/mod.rs", "z/src/lib.rs"]
            ],
            excluding: ["src/main.rs", "z/src/m.rs"]
        )
        XCTAssertEqual(paths, [
            "a/src/lib.rs", "a/src/main.rs", "a/Cargo.toml", "src/lib.rs", "Cargo.toml",
            "z/src/lib.rs", "z/src/main.rs", "z/Cargo.toml",
            "a/src/x.rs", "a/src/x/mod.rs", "z/src/m/mod.rs", "a/src/x/y.rs", "a/src/x/y/mod.rs"
        ])
    }

    /// The paths asked about are bounded, whether many packages or one deep package asks for them.
    func testContextPathsAreBounded() {
        let maximum = GitComparisonPlan.maximumRustContextPaths
        let directories = (0 ..< maximum).map { String(format: "p%04d/src", $0) }
        let wide = GitComparisonPlan.rustContextPaths(
            for: directories, guesses: ["p0000/src": ["p0000/src/a.rs"]], excluding: []
        )
        XCTAssertEqual(wide.count, maximum)
        XCTAssertEqual(wide.first, "p0000/src/lib.rs")
        XCTAssertEqual(wide.last, String(format: "p%04d/src/main.rs", maximum / 3))

        let modules = Set((0 ..< maximum).map { "src/m\($0).rs" })
        let deep = GitComparisonPlan.rustContextPaths(for: ["src"], guesses: ["src": modules], excluding: [])
        XCTAssertEqual(deep.count, maximum)
        XCTAssertEqual(Array(deep.prefix(4)), ["src/lib.rs", "src/main.rs", "Cargo.toml", "src/m0.rs"])
    }

    func testExplicitModuleAndCargoBenchKeepBothOwnersOnTheRelevantRevision() async throws {
        let repository = try TemporaryGitRepository()
        let root = "examples/demo/main.rs"
        let bench = "examples/demo/benches/mod.rs"
        let manifest = "examples/demo/Cargo.toml"
        let package = """
        [package]
        name = "nested"
        edition = "2021"
        autobenches = false
        """
        try repository.write(package, to: manifest)
        try repository.write("pub fn other() {}", to: "examples/demo/src/lib.rs")
        try repository.write("mod benches;\nfn main() { benches::hit(); }", to: root)
        try repository.write("pub fn hit() -> u8 { 1 }", to: bench)
        try repository.commit("module")
        try repository.write(package + "\n[[bench]]\nname = \"dual\"\npath = 'benches/mod.rs'\n", to: manifest)
        try repository.write("pub fn hit() -> u8 { 2 }", to: bench)
        try repository.commit("module and bench")

        let provider = GitCLIRevisionProvider()
        let comparison = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let file = try XCTUnwrap(comparison.files.first { $0.path == bench })
        let old = try XCTUnwrap(file.old)
        let new = try XCTUnwrap(file.new)
        let module = RustModules.Module(crate: "examples/demo", path: ["benches"])
        XCTAssertEqual(RustModules.Index(snapshots: [old]).modules(at: bench), [module])
        let dual = RustModules.Index(snapshots: [new])
        XCTAssertEqual(dual.modules(at: bench), [module, .init(crate: bench, path: [])])
        XCTAssertEqual(dual.packageLibraries(of: bench), ["examples/demo/src/lib.rs"])
    }

    func testCargoTargetEvidenceUsesManifestDiscoveryAndPackagePaths() {
        let manifest = RustCargoManifest("""
        [package]
        name = "rust-example"
        edition = "2021"
        autobins = false
        [[example]]
        path = 'tools/demo #1.rs' # path contains a hash
        """)
        XCTAssertEqual(manifest.libraryName, "rust_example")
        XCTAssertEqual(manifest.targets(in: "sample/src", files: [
            "sample/src/bin/skipped.rs", "sample/benches/case.rs", "sample/benches/helpers/more.rs",
            "sample/tests/nested/main.rs", "sample2/benches/outside.rs"
        ]), ["sample/benches/case.rs", "sample/tests/nested/main.rs", "sample/tools/demo #1.rs"])
    }

    func testUnchangedConfiguredLibraryKeepsItsIdentityAndFindsItsBinary() async throws {
        let repository = try TemporaryGitRepository()
        let library = "pkg/lib/entry.rs"
        let binary = "pkg/src/main.rs"
        try repository.write("""
        [package]
        name = "pkg"
        edition = "2021"
        [lib]
        name = "configured"
        path = "lib/entry.rs"
        """, to: "pkg/Cargo.toml")
        try repository.write("pub fn api() -> u8 { 1 }", to: library)
        try repository.write("fn main() { let _ = configured::api(); }", to: binary)
        try repository.commit("base")
        try repository.write("fn main() { assert_eq!(configured::api(), 1); }", to: binary)
        try repository.commit("changed binary")

        let result = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        XCTAssertEqual(result.files.map(\.path), [binary])
        for snapshot in [result.files.first?.old, result.files.first?.new] {
            let index = try RustModules.Index(snapshots: [XCTUnwrap(snapshot)])
            XCTAssertEqual(index.modules(at: library), [.init(crate: library, path: [])])
            XCTAssertEqual(index.externalCrates["configured"], [library])
            XCTAssertEqual(index.packageLibraries(of: binary), [library])
            XCTAssertEqual(index.packageLibraries(of: library), [])
        }
    }

    func testUnavailableConventionalConfiguredLibraryKeepsTheProvisionalIdentity() async throws {
        let repository = try TemporaryGitRepository()
        let root = "pkg/src/lib.rs"
        let binary = "pkg/src/main.rs"
        let child = "pkg/src/api.rs"
        try repository.write("""
        [package]
        name = "pkg"
        edition = "2021"
        [lib]
        name = "configured"
        """, to: "pkg/Cargo.toml")
        try repository.write("pub mod api;\n//" + String(repeating: "x", count: 66000), to: root)
        try repository.write("pub fn hit() -> u8 { 1 }", to: child)
        try repository.write("fn main() {}", to: binary)
        try repository.commit("oversized library root")
        try repository.write("pub fn hit() -> u8 { 2 }", to: child)
        try repository.write("fn main() { configured::api::hit(); }", to: binary)
        try repository.commit("change child and binary")

        let provider = GitCLIRevisionProvider()
        let unavailable = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let fallback = RustModules.Index(snapshots: unavailable.files.compactMap(\.new))
        XCTAssertEqual(fallback.externalCrates["configured"], ["pkg/src"])
        XCTAssertEqual(fallback.packageLibraries(of: binary), ["pkg/src"])

        try repository.write("pub mod api;", to: root)
        try repository.commit("readable root")
        try repository.write("pub fn hit() -> u8 { 3 }", to: child)
        try repository.write("fn main() { let _ = configured::api::hit(); }", to: binary)
        try repository.commit("change child and binary again")
        let available = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let declared = RustModules.Index(snapshots: available.files.compactMap(\.new))
        XCTAssertEqual(declared.externalCrates["configured"], [root])
        XCTAssertEqual(declared.packageLibraries(of: binary), [root])
    }

    func testConfiguredLibraryDoesNotClaimAnIndependentCratesName() async throws {
        let repository = try TemporaryGitRepository()
        let configured = "pkg/engine/src/lib.rs"
        let independent = "real/engine/src/lib.rs"
        let binary = "pkg/src/main.rs"
        try repository.write("""
        [package]
        name = "pkg"
        edition = "2021"
        [lib]
        name = "configured"
        path = "engine/src/lib.rs"
        [dependencies]
        engine = { path = "../real/engine" }
        """, to: "pkg/Cargo.toml")
        try repository.write("[package]\nname = \"engine\"\nedition = \"2021\"", to: "real/engine/Cargo.toml")
        try repository.write("fn main() {}", to: binary)
        for path in [configured, independent] {
            try repository.write("pub fn hit() -> u8 { 1 }", to: path)
        }
        try repository.commit("base")
        for path in [configured, independent] {
            try repository.write("pub fn hit() -> u8 { 2 }", to: path)
        }
        try repository.write("fn main() { configured::hit(); engine::hit(); }", to: binary)
        try repository.commit("both libraries and the binary changed")

        let provider = GitCLIRevisionProvider()
        let comparison = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let index = RustModules.Index(snapshots: comparison.files.compactMap(\.new))
        XCTAssertEqual(index.externalCrates["configured"], [configured])
        XCTAssertEqual(index.externalCrates["engine"], [independent])
        XCTAssertEqual(index.packageLibraries(of: binary), [configured])

        let child = "pkg/engine/src/api.rs"
        try repository.write("pub mod api;\n//" + String(repeating: "x", count: 66000), to: configured)
        try repository.write("pub fn hit() -> u8 { 1 }", to: child)
        try repository.commit("custom root exceeds the supplemental read budget")
        try repository.write("pub fn hit() -> u8 { 3 }", to: independent)
        try repository.write("pub fn hit() -> u8 { 2 }", to: child)
        try repository.write("fn main() { let _ = engine::hit(); }", to: binary)
        try repository.commit("child, independent crate, and binary changed")

        let unavailable = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let partial = RustModules.Index(snapshots: unavailable.files.compactMap(\.new))
        XCTAssertNil(partial.externalCrates["configured"])
        XCTAssertEqual(partial.externalCrates["engine"], [independent])
        XCTAssertEqual(partial.packageLibraries(of: binary), [])
    }

    func testCustomTargetDiscoversUnchangedAncestorManifestOnBothComparisonKinds() async throws {
        let repository = try TemporaryGitRepository()
        let root = "sample/tools/demo.rs"
        try repository.write("[workspace]\nmembers = [\"sample\"]", to: "Cargo.toml")
        try repository.write("""
        [package]
        name = "sample"
        edition = "2021"
        [[bin]]
        name = "demo"
        path = "tools/demo.rs"
        """, to: "sample/Cargo.toml")
        for revision in 1 ... 3 {
            try repository.write("fn main() { let _ = \(revision); }", to: root)
            if revision < 3 {
                try repository.commit("revision \(revision)")
            }
        }
        let provider = GitCLIRevisionProvider()
        let commits = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let working = try await provider.comparison(
            repositoryURL: repository.url, spec: RevisionSpec(base: .commit("HEAD"), target: .workingTree)
        )
        for comparison in [commits, working] {
            XCTAssertEqual(comparison.files.map(\.path), [root])
            for snapshot in [comparison.files.first?.old, comparison.files.first?.new] {
                let index = try RustModules.Index(snapshots: [XCTUnwrap(snapshot)])
                XCTAssertEqual(index.modules(at: root), [.init(crate: root, path: [])])
            }
        }
    }

    func testUnchangedCustomRootDiscoversOnlyItsDeclaredDescendantsOnEachSide() async throws {
        let repository = try TemporaryGitRepository()
        let root = "pkg/lib/entry.rs"
        let intermediate = "pkg/lib/nested/implementation.rs"
        let child = "pkg/lib/nested/api.rs"
        let orphan = "pkg/lib/nested/orphan.rs"
        try repository.write("""
        [package]
        name = "pkg"
        edition = "2021"
        [lib]
        name = "configured"
        path = "lib/entry.rs"
        """, to: "pkg/Cargo.toml")
        try repository.write("#[path = r#\"nested/implementation.rs\"#] pub mod group;", to: root)
        try repository.write("pub mod api;", to: intermediate)
        try repository.write("pub fn hit() -> u8 { 1 }", to: child)
        try repository.write("pub fn unused() -> u8 { 1 }", to: orphan)
        try repository.commit("custom root with one descendant")
        try repository.write("pub fn hit() -> u8 { 2 }", to: child)
        try repository.write("pub fn unused() -> u8 { 2 }", to: orphan)
        try repository.commit("only the descendant and an unrelated sibling change")

        let provider = GitCLIRevisionProvider()
        let commits = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        XCTAssertEqual(commits.files.map(\.path).sorted(), [child, orphan])
        for snapshots in [commits.files.compactMap(\.old), commits.files.compactMap(\.new)] {
            let indexed = RustModules.Index(snapshots: snapshots)
            XCTAssertEqual(indexed.modules(at: child), [.init(crate: root, path: ["group", "api"])])
            XCTAssertEqual(indexed.externalCrates["configured"], [root])
            XCTAssertNil(snapshots.first { $0.path == orphan }?.rustRevisionContext)
        }

        try repository.write("pub fn hit() -> u8 { 3 }", to: child)
        _ = try repository.git(["add", child])
        try repository.write("#[path = \"api.rs\"] pub mod renamed;", to: intermediate)
        try repository.write("pub fn hit() -> u8 { 4 }", to: child)
        let staged = try await provider.comparison(
            repositoryURL: repository.url, spec: RevisionSpec(base: .commit("HEAD"), target: .index)
        )
        let working = try await provider.comparison(
            repositoryURL: repository.url, spec: RevisionSpec(base: .index, target: .workingTree)
        )
        let committedOwner = RustModules.Module(crate: root, path: ["group", "api"])
        for snapshots in [
            staged.files.compactMap(\.old),
            staged.files.compactMap(\.new),
            working.files.compactMap(\.old)
        ] {
            XCTAssertEqual(RustModules.Index(snapshots: snapshots).modules(at: child), [committedOwner])
        }
        let current = RustModules.Index(snapshots: working.files.compactMap(\.new))
        XCTAssertEqual(current.modules(at: child), [.init(crate: root, path: ["group", "renamed"])])
    }

    func testUnreadableAlternateModuleFileDoesNotProveOwnership() async throws {
        let repository = try TemporaryGitRepository()
        let root = "pkg/lib/entry.rs"
        let child = "pkg/lib/api.rs"
        try repository.write("""
        [package]
        name = "pkg"
        [lib]
        name = "configured"
        path = "lib/entry.rs"
        """, to: "pkg/Cargo.toml")
        try repository.write("pub mod api;", to: root)
        try repository.write("pub fn hit() -> u8 { 1 }", to: child)
        try repository.write("//" + String(repeating: "x", count: 66000), to: "pkg/lib/api/mod.rs")
        try repository.commit("ambiguous module paths")
        try repository.write("pub fn hit() -> u8 { 2 }", to: child)
        try repository.commit("child changed")

        let provider = GitCLIRevisionProvider()
        let comparison = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let snapshot = try XCTUnwrap(comparison.files.first?.new)
        XCTAssertNil(snapshot.rustRevisionContext)
        XCTAssertEqual(RustModules.Index(snapshots: [snapshot]).modules(at: child), [
            .init(crate: "pkg/lib", path: ["api"])
        ])
    }

    func testManualPathlessBinariesKeepTheirRootsAndExcludeUnlistedModules() async throws {
        let repository = try TemporaryGitRepository()
        let bin = "src/bin/z.rs"
        let unlisted = "src/bin/unlisted.rs"
        let other = "src/bin/a.rs"
        try repository.write("""
        [package]
        name = "pkg"
        edition = "2021"
        autobins = false
        [[bin]]
        name = "a"
        [[bin]]
        name = "z"
        """, to: "Cargo.toml")
        try repository.write("mod z; mod unlisted; fn main() {}", to: other)
        try repository.write("fn main() {}", to: bin)
        try repository.write("pub fn helper() {}", to: unlisted)
        try repository.commit("base")
        try repository.write("mod z; mod unlisted; fn main() { unlisted::helper(); }", to: other)
        try repository.write("fn main() { let _ = 2; }", to: bin)
        try repository.write("pub fn helper() { let _ = 3; }", to: unlisted)
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        let index = RustModules.Index(snapshots: comparison.files.compactMap(\.new))
        XCTAssertEqual(index.modules(at: bin), [.init(crate: bin, path: []), .init(crate: other, path: ["z"])])
        XCTAssertEqual(index.modules(at: unlisted), [.init(crate: other, path: ["unlisted"])])
    }

    func testNamedTargetsUseOnlyUnambiguousCargoPaths() {
        let manifest = RustCargoManifest("""
        [package]
        name = "pkg"
        edition = "2021"
        autobins = false
        autoexamples = false
        autotests = false
        autobenches = false
        [[bin]]
        name = "pkg"
        [[example]]
        name = "demo"
        [[test]]
        name = "api"
        [[bench]]
        name = "timing"
        """)
        XCTAssertEqual(manifest.targets(in: "src", files: [
            "src/main.rs", "src/bin/unlisted.rs", "examples/demo/main.rs",
            "tests/api.rs", "benches/timing.rs", "benches/timing/main.rs"
        ]), ["src/main.rs", "examples/demo/main.rs", "tests/api.rs"])
        XCTAssertEqual(GitComparisonPlan.rustAncestorManifests(
            of: ["sample/tools/demo.rs", "other/src/main.rs"],
            excluding: ["other/src/Cargo.toml"],
            maximum: 2
        ), ["sample/tools/Cargo.toml", "other/Cargo.toml"])
    }

    func testManyExistingManifestsCannotCrowdOutTheFirstCrateRoot() async throws {
        let repository = try TemporaryGitRepository()
        let packages = (0 ..< GitComparisonPlan.maximumRustContextTexts).map { String(format: "p%03d", $0) }
        for package in packages {
            try repository.write("[package]\nname = \"\(package)\"\nversion = \"0.0.0\"", to: "\(package)/Cargo.toml")
            try repository.write("mod tests;", to: "\(package)/src/lib.rs")
        }
        for revision in 1 ... 3 {
            for package in packages {
                try repository.write("pub fn hit() -> u8 { \(revision) }", to: "\(package)/src/tests/mod.rs")
            }
            if revision < 3 {
                try repository.commit("revision \(revision)")
            }
        }
        let provider = GitCLIRevisionProvider()
        let commits = try await provider.comparison(repositoryURL: repository.url, base: "HEAD^", target: "HEAD")
        let working = try await provider.comparison(
            repositoryURL: repository.url, spec: RevisionSpec(base: .commit("HEAD"), target: .workingTree)
        )
        let path = "p000/src/tests/mod.rs"
        for comparison in [commits, working] {
            let file = try XCTUnwrap(comparison.files.first { $0.path == path })
            for snapshot in [file.old, file.new] {
                let index = try RustModules.Index(snapshots: [XCTUnwrap(snapshot)])
                XCTAssertEqual(index.modules(at: path), [.init(crate: "p000/src/lib.rs", path: ["tests"])])
                XCTAssertFalse(index.isTest(path))
            }
        }
    }

    /// A cap on texts counts the files that exist, in the order asked, on a commit and in the working tree.
    func testOptionalTextsStopAfterTheMaximumThatExist() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("pub mod a;\n", to: "src/lib.rs")
        try repository.write("pub mod b;\n", to: "src/a.rs")
        try repository.commit("base")
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/usr/bin/git"), environment: nil)
        let plan = try await GitComparisonPlan.resolve(
            RevisionSpec(base: .commit("HEAD"), target: .workingTree), runner: runner, repositoryURL: repository.url
        )
        let asked = ["src/missing.rs", "src/a.rs", "src/lib.rs"]
        for source in [plan.base, plan.target] {
            let capped = try await plan.optionalSourceTexts(
                asked, source: source, runner: runner, limit: 1024, maximumTexts: 1
            )
            XCTAssertEqual(capped.map(\.0), ["src/a.rs"])
            XCTAssertEqual(capped.map(\.1), ["pub mod b;\n"])
            let every = try await plan.optionalSourceTexts(asked, source: source, runner: runner, limit: 1024)
            XCTAssertEqual(every.map(\.0), ["src/a.rs", "src/lib.rs"])
        }
    }
}
