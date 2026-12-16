import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// What a comparison's Rust revision context says about the implicit prelude of a changed file's modules: its
/// package's Cargo edition, and the `#![no_std]` and `#[no_implicit_prelude]` attributes of files it does not change.
final class PR89RustPreludeContextTests: XCTestCase {
    /// A changed module reads its package's edition from the manifest, and its unchanged crate root's `#![no_std]` and
    /// `#[no_implicit_prelude]` from the files that the context reads beside it.
    func testAChangedModuleHasThePreludeOfItsPackageAndCrateRoot() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("[package]\nname = \"pkg\"\nedition = \"2018\"\n", to: "pkg/Cargo.toml")
        try repository.write("#![no_std]\nmod user;\n#[no_implicit_prelude]\nmod bare;\n", to: "pkg/src/lib.rs")
        try repository.write("pub fn hit() -> u8 { 1 }", to: "pkg/src/user.rs")
        try repository.write("pub fn miss() -> u8 { 1 }", to: "pkg/src/bare.rs")
        try repository.commit("base")
        try repository.write("pub fn hit() -> u8 { 2 }", to: "pkg/src/user.rs")
        try repository.write("pub fn miss() -> u8 { 2 }", to: "pkg/src/bare.rs")
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        let snapshots = comparison.files.compactMap(\.new)
        XCTAssertEqual(snapshots.map(\.path).sorted(), ["pkg/src/bare.rs", "pkg/src/user.rs"])
        let index = RustModules.Index(snapshots: snapshots)
        let user = index.prelude(of: .init(crate: "pkg/src/lib.rs", path: ["user"]))
        XCTAssertEqual(user.edition, 2018)
        XCTAssertFalse(user.isStandard)
        XCTAssertTrue(user.isImplicit)
        XCTAssertFalse(index.prelude(of: .init(crate: "pkg/src/lib.rs", path: ["bare", "inner"])).isImplicit)
    }

    /// A package that inherits its workspace's edition has that edition, and one whose manifest names none has
    /// Cargo's default of 2015.
    func testAnInheritedOrMissingEditionIsThePackagesEdition() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("""
        [workspace]
        members = ["member", "plain"]
        [workspace.package]
        edition = "2015"
        """, to: "Cargo.toml")
        try repository.write("[package]\nname = \"member\"\nedition.workspace = true\n", to: "member/Cargo.toml")
        try repository.write("[package]\nname = \"plain\"\n", to: "plain/Cargo.toml")
        for package in ["member", "plain"] {
            try repository.write("pub fn hit() -> u8 { 1 }", to: "\(package)/src/lib.rs")
        }
        try repository.commit("base")
        for package in ["member", "plain"] {
            try repository.write("pub fn hit() -> u8 { 2 }", to: "\(package)/src/lib.rs")
        }
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        for snapshot in comparison.files.compactMap(\.new) {
            let index = RustModules.Index(snapshots: [snapshot])
            XCTAssertEqual(index.prelude(of: .init(crate: snapshot.path, path: [])).edition, 2015, snapshot.path)
        }
        XCTAssertEqual(comparison.files.count, 2)
    }

    /// A binary target has its package's edition, which the context records by the package's source directory.
    func testATargetOfAPackageHasItsPackagesEdition() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("[package]\nname = \"pkg\"\nedition = \"2021\"\n", to: "pkg/Cargo.toml")
        try repository.write("pub fn lib() {}", to: "pkg/src/lib.rs")
        try repository.write("fn main() { let _ = 1; }", to: "pkg/src/bin/tool.rs")
        try repository.commit("base")
        try repository.write("fn main() { let _ = 2; }", to: "pkg/src/bin/tool.rs")
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        let snapshot = try XCTUnwrap(comparison.files.first?.new)
        let prelude = RustModules.Index(snapshots: [snapshot])
            .prelude(of: .init(crate: "pkg/src/bin/tool.rs", path: []))
        XCTAssertEqual(prelude.edition, 2021)
        XCTAssertTrue(prelude.isStandard)
        XCTAssertTrue(prelude.isImplicit)
        XCTAssertEqual(snapshot.rustRevisionContext?.editions, ["pkg/src": 2021])
    }
}
