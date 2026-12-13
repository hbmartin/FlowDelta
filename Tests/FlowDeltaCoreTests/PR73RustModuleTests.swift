@testable import FlowDeltaCore
import Foundation
import XCTest

/// Which crate a Cargo target belongs to, which modules are conditional and what a self-named `use` binds.
final class PR73RustModuleTests: XCTestCase {
    private func index(_ sources: [String: String]) -> RustModules.Index {
        RustModules.Index(snapshots: sources.map {
            SourceSnapshot(path: $0.key, revision: RevisionIdentity("r"), language: .rust, text: $0.value)
        })
    }

    /// A package nested under another package's `examples/` has targets of its own. With no `src` on the path and no
    /// known package, the innermost target directory holds the crate, so a test of the nested package is a crate
    /// root and not a module of an example called `demo`.
    func testTargetOfAPackageNestedUnderExamplesIsItsOwnCrate() {
        let test = "examples/demo/tests/api.rs"
        let shared = "examples/demo/tests/common/mod.rs"
        XCTAssertEqual(RustModules.crate(ofPath: test), test)
        XCTAssertEqual(RustModules.module(ofPath: test), [])

        let alone = index([test: "mod common;\nfn run() {}", shared: "pub fn setup() {}"])
        XCTAssertEqual(alone.modules(at: test), [.init(crate: test, path: [])])
        XCTAssertEqual(alone.modules(at: shared), [.init(crate: test, path: ["common"])])
        XCTAssertEqual(alone.packageLibraries(of: test), [])

        let library = "examples/demo/src/lib.rs"
        let linked = index([test: "fn run() {}", library: "pub fn hit() {}"])
        XCTAssertEqual(linked.modules(at: test), [.init(crate: test, path: [])])
        XCTAssertEqual(linked.packageLibraries(of: test), [library])
    }

    /// A directory called `tests` below a package's `src` is a module of that package, with or without the files
    /// that declare it.
    func testTargetNamedDirectoryUnderSourceStaysAModule() {
        let cases = "pkg/src/parser/tests/cases.rs"
        XCTAssertEqual(RustModules.crate(ofPath: cases), "pkg/src")
        XCTAssertEqual(RustModules.module(ofPath: cases), ["parser", "tests", "cases"])
        XCTAssertEqual(
            index([cases: "pub fn case() {}"]).modules(at: cases),
            [.init(crate: "pkg/src", path: ["parser", "tests", "cases"])]
        )

        let declared = index([
            "pkg/src/lib.rs": "mod parser;",
            "pkg/src/parser/mod.rs": "mod tests;",
            "pkg/src/parser/tests/mod.rs": "mod cases;",
            cases: "pub fn case() {}"
        ])
        XCTAssertEqual(
            declared.modules(at: cases),
            [.init(crate: "pkg/src/lib.rs", path: ["parser", "tests", "cases"])]
        )
    }

    /// An inner `#![cfg(test)]` gates the file or the inline module it starts, however plainly a parent declares it,
    /// and what that module declares in turn.
    func testInnerCfgMakesAPlainlyDeclaredModuleConditional() {
        let index = index([
            "src/lib.rs": """
            mod tests;
            mod support {
                // Shared by unit tests.
                #![cfg(test)]
                mod tests;
            }
            mod plain { #![allow(dead_code)] mod tests; }
            mod gated;
            mod lints;
            mod blocks;
            """,
            "src/tests/mod.rs": "//! Helpers.\n#![cfg(test)]\npub fn helper() {}",
            "src/support/tests/mod.rs": "pub fn helper() {}",
            "src/plain/tests/mod.rs": "#![allow(dead_code)]\npub fn helper() {}",
            "src/gated/mod.rs": "#![cfg(any(test, feature = \"testing\"))]\nmod tests;",
            "src/gated/tests/mod.rs": "pub fn helper() {}",
            "src/lints/mod.rs": "mod tests;",
            "src/lints/tests/mod.rs": "#![cfg_attr(test, allow(unused))]\npub fn helper() {}",
            // An inner attribute of a function or an `impl` gates that item, not the file around it.
            "src/blocks/mod.rs": "fn only() { #![cfg(test)] }\nimpl Kind { #![cfg(test)] }\nmod tests;",
            "src/blocks/tests/mod.rs": "pub fn helper() {}"
        ])
        XCTAssertTrue(index.isTest("src/tests/mod.rs"))
        XCTAssertTrue(index.isTest("src/support/tests/mod.rs"))
        XCTAssertFalse(index.isTest("src/plain/tests/mod.rs"))
        XCTAssertTrue(index.isTest("src/gated/tests/mod.rs"))
        XCTAssertTrue(index.isTest("src/lints/tests/mod.rs"))
        XCTAssertFalse(index.isTest("src/blocks/tests/mod.rs"))
    }

    /// The same when the gated module file is unchanged and only its declarations come with the revision, and after
    /// those declarations are encoded and decoded.
    func testInnerCfgOfAnUnchangedModuleFileSurvivesTheRevisionContext() throws {
        var context = RustModules.RevisionContext()
        context.modules["src/tests/mod.rs"] = RustModules.moduleDeclarations(in: "#![cfg(test)]\nmod deep;")
        context.modules["src/open/tests/mod.rs"] = RustModules.moduleDeclarations(in: "mod deep;")
        let decoded = try JSONDecoder().decode(
            RustModules.RevisionContext.self, from: JSONEncoder().encode(context)
        )
        XCTAssertEqual(decoded, context)
        let revision = RevisionIdentity("r")
        let index = RustModules.Index(snapshots: [
            SourceSnapshot(path: "src/lib.rs", revision: revision, language: .rust, text: "mod tests;\nmod open;")
                .with(rustRevisionContext: decoded),
            SourceSnapshot(path: "src/open.rs", revision: revision, language: .rust, text: "mod tests;"),
            SourceSnapshot(path: "src/tests/deep.rs", revision: revision, language: .rust, text: "pub fn helper() {}"),
            SourceSnapshot(
                path: "src/open/tests/deep.rs", revision: revision, language: .rust, text: "pub fn helper() {}"
            )
        ])
        XCTAssertTrue(index.isTest("src/tests/deep.rs"))
        XCTAssertFalse(index.isTest("src/open/tests/deep.rs"))
        // Declarations recorded before modules could be conditional still decode.
        let earlier = try JSONDecoder().decode(
            RustModules.ModuleDeclarations.self, from: Data(#"{"external":[["a"]],"declared":[["a"]]}"#.utf8)
        )
        XCTAssertEqual(earlier.external, [["a"]])
    }
}
