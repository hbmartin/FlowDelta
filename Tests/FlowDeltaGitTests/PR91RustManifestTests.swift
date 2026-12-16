import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// A Cargo manifest names its keys and tables as TOML does: a key part may be bare, a basic string or a literal
/// string, with whitespace around the dots of a dotted key or header, and Cargo reads each spelling the same way.
final class PR91RustManifestTests: XCTestCase {
    /// A quoted `edition` key, in the `[package]` table or as a dotted key of the root table, is the package's edition.
    func testAQuotedEditionKeyIsThePackagesEdition() {
        let manifests = [
            "[package]\nname = \"pkg\"\n\"edition\" = \"2021\"",
            "[package]\nname = \"pkg\"\n'edition' = '2021'",
            "[\"package\"]\nname = \"pkg\"\nedition = \"2021\"",
            "[ 'package' ]\n\"name\" = \"pkg\"\nedition = \"2021\"",
            "package.name = \"pkg\"\npackage.\"edition\" = \"2021\"",
            "\"package\" . name = \"pkg\"\n\"package\".edition = \"2021\""
        ]
        for text in manifests {
            let manifest = RustCargoManifest(text)
            XCTAssertTrue(manifest.isPackage, text)
            XCTAssertEqual(manifest.edition, 2021, text)
        }
    }

    /// A quoted key also inherits the workspace's edition, and a workspace names its edition by quoted keys too.
    func testQuotedKeysInheritAndDeclareTheWorkspaceEdition() {
        for inherited in [
            "\"edition\".workspace = true",
            "edition . 'workspace' = true",
            "edition = { \"workspace\" = true }"
        ] {
            var manifest = RustCargoManifest("[package]\nname = \"member\"\n\(inherited)")
            XCTAssertTrue(manifest.inheritsEdition, inherited)
            manifest.inheritedEdition = 2018
            XCTAssertEqual(manifest.edition, 2018, inherited)
        }
        for workspace in [
            "[workspace]\npackage.\"edition\" = \"2018\"",
            "[\"workspace\".'package']\nedition = \"2018\"",
            "[workspace . package]\n\"edition\" = \"2018\""
        ] {
            let manifest = RustCargoManifest(workspace)
            XCTAssertTrue(manifest.isWorkspace, workspace)
            XCTAssertEqual(manifest.workspaceEdition, 2018, workspace)
        }
    }

    /// A target table names its kind, name and path by quoted keys as well.
    func testQuotedKeysNameATargetAndItsPath() {
        let manifest = RustCargoManifest("""
        [package]
        name = "pkg"
        edition = "2021"
        [[ "bin" ]]
        "name" = "tool"
        'path' = "tools/tool.rs"
        ["lib"]
        "path" = "lib/entry.rs"
        """)
        XCTAssertEqual(manifest.configuredTargets(in: "src", files: []), ["tools/tool.rs", "lib/entry.rs"])
        XCTAssertEqual(manifest.libraryRoot(in: "src", files: []), "lib/entry.rs")
    }

    /// Cargo's edition for a package that quotes the key reaches the comparison's revision context.
    func testAQuotedEditionKeyReachesTheRevisionContext() async throws {
        let repository = try TemporaryGitRepository()
        try repository.write("[package]\nname = \"pkg\"\n\"edition\" = \"2021\"\n", to: "pkg/Cargo.toml")
        try repository.write("pub fn hit() -> u8 { 1 }", to: "pkg/src/lib.rs")
        try repository.commit("base")
        try repository.write("pub fn hit() -> u8 { 2 }", to: "pkg/src/lib.rs")
        try repository.commit("target")

        let comparison = try await GitCLIRevisionProvider().comparison(
            repositoryURL: repository.url, base: "HEAD^", target: "HEAD"
        )
        let snapshot = try XCTUnwrap(comparison.files.first?.new)
        XCTAssertEqual(snapshot.rustRevisionContext?.editions, ["pkg/src": 2021])
        let prelude = RustModules.Index(snapshots: [snapshot]).prelude(of: .init(crate: "pkg/src/lib.rs", path: []))
        XCTAssertEqual(prelude.edition, 2021)
    }
}
