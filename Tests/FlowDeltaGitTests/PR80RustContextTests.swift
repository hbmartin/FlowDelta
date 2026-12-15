import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// How a comparison shares its Cargo context budget between the changed crate and far configured targets, and which
/// edition a package that inherits its edition from an unread workspace gets.
final class PR80RustContextTests: XCTestCase {
    private static let renamed = "crates/inner/src/a/renamed.rs"

    /// A root package with 220 examples, each given `example` as its text, and a nested package whose intermediate
    /// module renames the changed file with a path attribute.
    private func farExamples(example: (String) -> String, extra: (String) -> String? = { _ in nil }) async throws
        -> RevisionComparison
    {
        let repository = try TemporaryGitRepository()
        let examples = (0 ..< 220).map { String(format: "e%03d", $0) }
        try repository.write(
            "[package]\nname = \"root\"\nedition = \"2021\"\n"
                + examples.map { "[[example]]\nname = \"\($0)\"\n" }.joined(),
            to: "Cargo.toml"
        )
        for name in examples {
            try repository.write(example(name), to: "examples/\(name).rs")
            if let text = extra(name) {
                try repository.write(text, to: "examples/shared/\(name).rs")
            }
        }
        try repository.write("[package]\nname = \"inner\"\nedition = \"2021\"", to: "crates/inner/Cargo.toml")
        try repository.write("pub mod a;", to: "crates/inner/src/lib.rs")
        try repository.write("#[path = \"a/renamed.rs\"] pub mod b;", to: "crates/inner/src/a.rs")
        try repository.write("pub fn hit() -> u8 { 1 }", to: Self.renamed)
        try repository.commit("base")
        try repository.write("pub fn hit() -> u8 { 2 }", to: Self.renamed)
        try repository.commit("target")
        return try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
    }

    private func assertRenamedThroughPathAttribute(
        _ comparison: RevisionComparison, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(comparison.files.map(\.path), [Self.renamed], file: file, line: line)
        for snapshot in [comparison.files.first?.old, comparison.files.first?.new] {
            let index = try RustModules.Index(snapshots: [XCTUnwrap(snapshot, file: file, line: line)])
            XCTAssertEqual(
                index.modules(at: Self.renamed),
                [.init(crate: "crates/inner/src/lib.rs", path: ["a", "b"])],
                file: file,
                line: line
            )
        }
    }

    /// Far configured targets in an ancestor manifest cannot spend the texts that the changed crate's intermediate
    /// module files need, so a path attribute on the way down to the changed file is still read.
    func testFarConfiguredTargetsLeaveTextsForTheChangedCrate() async throws {
        let comparison = try await farExamples(example: { _ in "fn main() {}" })
        try assertRenamedThroughPathAttribute(comparison)
    }

    /// Path attributes in far targets that lead away from the changed file wait for the changed crate's module
    /// files, so they cannot spend the texts left after the far roots either.
    func testFarTargetPathAttributesWaitForTheChangedCrate() async throws {
        let comparison = try await farExamples(
            example: { "#[path = \"shared/\($0).rs\"] mod helper;\nfn main() {}" },
            extra: { _ in "pub fn helper() {}" }
        )
        try assertRenamedThroughPathAttribute(comparison)
    }

    private static let benches: Set<String> = ["src/lib.rs", "benches/perf.rs", "benches/other.rs"]

    /// A package that inherits its edition from a workspace manifest that was not read keeps discovering targets of
    /// a kind it also declares, as workspace inheritance came long after the 2018 edition.
    func testUnknownInheritedEditionKeepsDiscoveringDeclaredKinds() {
        for edition in ["edition.workspace = true", "edition = { workspace = true }"] {
            let manifest = RustCargoManifest("""
            [package]
            name = "member"
            \(edition)
            [[bench]]
            name = "perf"
            """)
            XCTAssertNil(manifest.inheritedEdition)
            XCTAssertEqual(manifest.targets(in: "src", files: Self.benches), Self.benches, edition)
        }
    }

    /// A workspace manifest that was read and says 2015 still turns off discovery of a declared kind.
    func testInheritedEdition2015TurnsOffDiscoveryOfDeclaredKinds() {
        var manifest = RustCargoManifest("""
        [package]
        name = "member"
        edition.workspace = true
        [[bench]]
        name = "perf"
        """)
        manifest.inheritedEdition = 2015
        XCTAssertEqual(manifest.targets(in: "src", files: Self.benches), ["src/lib.rs", "benches/perf.rs"])
    }

    func testDottedWorkspaceEditionControlsBenchmarkDiscoveryOnEachSide() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("""
        [package]
        name = "member"
        edition.workspace = true
        [[bench]]
        name = "perf"
        """, to: "member/Cargo.toml")
        try repository.write("", to: "member/src/lib.rs")
        try repository.write("mod other; fn main() {}", to: "member/benches/perf.rs")
        let path = "member/benches/other.rs"
        for edition in [2015, 2018] {
            try repository.write("""
            [workspace]
            members = ["member"]
            package . edition = "\(edition)"
            """, to: "Cargo.toml")
            try repository.write("pub fn hit() -> u16 { \(edition) }", to: path)
            try repository.commit("edition \(edition)")
        }
        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        let change = try XCTUnwrap(comparison.files.first { $0.path == path })
        let old = try RustModules.Index(snapshots: [XCTUnwrap(change.old)])
        let new = try RustModules.Index(snapshots: [XCTUnwrap(change.new)])
        let included = RustModules.Module(crate: "member/benches/perf.rs", path: ["other"])
        XCTAssertEqual(old.modules(at: path), [included])
        XCTAssertEqual(new.modules(at: path), [included, .init(crate: path, path: [])])
    }
}
