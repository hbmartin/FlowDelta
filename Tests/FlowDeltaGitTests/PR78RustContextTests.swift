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
}
