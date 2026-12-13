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

    /// Manifests come first, then crate roots, then module guesses in turns across packages with the shallowest
    /// first; changed files are not asked about, and no path is asked about twice.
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
            "a/Cargo.toml", "Cargo.toml", "z/Cargo.toml",
            "a/src/lib.rs", "a/src/main.rs", "src/lib.rs", "z/src/lib.rs", "z/src/main.rs",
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
        XCTAssertEqual(wide.first, "p0000/Cargo.toml")
        XCTAssertEqual(wide.last, String(format: "p%04d/Cargo.toml", maximum - 1))

        let modules = Set((0 ..< maximum).map { "src/m\($0).rs" })
        let deep = GitComparisonPlan.rustContextPaths(for: ["src"], guesses: ["src": modules], excluding: [])
        XCTAssertEqual(deep.count, maximum)
        XCTAssertEqual(Array(deep.prefix(4)), ["Cargo.toml", "src/lib.rs", "src/main.rs", "src/m0.rs"])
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
