@testable import FlowDeltaCore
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
}
