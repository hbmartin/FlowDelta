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

    func testExplicitModuleTakesPrecedenceOverAnInferredNestedTarget() {
        let root = "examples/demo/main.rs"
        let child = "examples/demo/benches/mod.rs"
        let modules = index([root: "mod benches;\nfn main() {}", child: "pub fn hit() {}"])
        XCTAssertEqual(modules.modules(at: child), [.init(crate: "examples/demo", path: ["benches"])])

        let library = "examples/demo/src/lib.rs"
        let nested = index([root: "mod benches;\nfn main() {}", child: "pub fn hit() {}", library: "pub fn other() {}"])
        XCTAssertEqual(nested.modules(at: child), [.init(crate: "examples/demo", path: ["benches"])])
    }

    func testAmbiguousModuleFilesDoNotCreateAnExplicitEdge() {
        let root = "examples/demo/main.rs"
        let ambiguous = index([
            root: "mod benches;\nfn main() {}",
            "examples/demo/benches.rs": "mod flat_child;",
            "examples/demo/benches/mod.rs": "mod directory_child;",
            "examples/demo/benches/flat_child.rs": "",
            "examples/demo/benches/directory_child.rs": ""
        ])
        for name in ["flat_child", "directory_child"] {
            let module = RustModules.Module(crate: "examples/demo", path: ["benches", name])
            XCTAssertFalse(ambiguous.modules(at: "examples/demo/benches/\(name).rs").contains(module))
        }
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
            mod applied;
            mod blocks;
            mod docs;
            mod nested;
            mod outer;
            """,
            "src/tests/mod.rs": "//! Helpers.\n#![cfg(test)]\npub fn helper() {}",
            "src/support/tests/mod.rs": "pub fn helper() {}",
            "src/plain/tests/mod.rs": "#![allow(dead_code)]\npub fn helper() {}",
            "src/gated/mod.rs": "#![cfg(any(test, feature = \"testing\"))]\nmod tests;",
            "src/gated/tests/mod.rs": "pub fn helper() {}",
            "src/lints/mod.rs": "mod tests;",
            // A `cfg_attr` gates only when the attribute it applies is a `cfg`.
            "src/lints/tests/mod.rs": "#![cfg_attr(test, allow(unused))]\npub fn helper() {}",
            "src/applied/mod.rs": "mod tests;",
            "src/applied/tests/mod.rs": "#![cfg_attr(feature = \"slow\", cfg(test))]\npub fn helper() {}",
            "src/docs/mod.rs": "mod tests;",
            "src/docs/tests/mod.rs": "#![cfg_attr(test, doc = \"Use cfg(flag) in examples\")]\npub fn helper() {}",
            "src/nested/mod.rs": "mod tests;",
            "src/nested/tests/mod.rs": "#![cfg_attr(unix, cfg_attr(test, cfg /* comment */ (test)))]",
            "src/outer/mod.rs": "#[cfg_attr(test, allow(unused))] mod tests;",
            "src/outer/tests/mod.rs": "pub fn helper() {}",
            // An inner attribute of a function or an `impl` gates that item, not the file around it.
            "src/blocks/mod.rs": "fn only() { #![cfg(test)] }\nimpl Kind { #![cfg(test)] }\nmod tests;",
            "src/blocks/tests/mod.rs": "pub fn helper() {}"
        ])
        XCTAssertTrue(index.isTest("src/tests/mod.rs"))
        XCTAssertTrue(index.isTest("src/support/tests/mod.rs"))
        XCTAssertFalse(index.isTest("src/plain/tests/mod.rs"))
        XCTAssertTrue(index.isTest("src/gated/tests/mod.rs"))
        XCTAssertFalse(index.isTest("src/lints/tests/mod.rs"))
        XCTAssertTrue(index.isTest("src/applied/tests/mod.rs"))
        XCTAssertFalse(index.isTest("src/docs/tests/mod.rs"))
        XCTAssertTrue(index.isTest("src/nested/tests/mod.rs"))
        XCTAssertFalse(index.isTest("src/outer/tests/mod.rs"))
        XCTAssertFalse(index.isTest("src/blocks/tests/mod.rs"))
    }

    func testLiteralModulePathsAndRestrictedImportsSurviveSavedContext() throws {
        let facts = try XCTUnwrap(RustModules.moduleDeclarations(in: """
        #[path = "elsewhere"] mod inside {
            #[path = r#"renamed.rs"#] pub mod name;
        }
        mod prelude { pub(self) use crate::Example as _; }
        """))
        let encoded = try JSONEncoder().encode(facts)
        let decoded = try JSONDecoder().decode(RustModules.ModuleDeclarations.self, from: encoded)
        XCTAssertEqual(decoded, facts)
        let files = RustModules.ModuleFile(root: "src/lib.rs").children(in: decoded)
        XCTAssertEqual(files.first?.files.map(\.path), ["src/elsewhere/renamed.rs"])
        XCTAssertEqual(files.first?.module, ["inside", "name"])
        XCTAssertEqual(decoded.anonymousExports?.first?.visibility, .restricted(["self"]))
        let legacy = """
        {"external":[],"declared":[],
         "anonymousExports":[{"path":["Example"],"local":"_","module":[],"absolute":false}]}
        """
        let prior = try JSONDecoder().decode(RustModules.ModuleDeclarations.self, from: Data(legacy.utf8))
        XCTAssertNil(prior.anonymousExports?.first?.visibility)
        XCTAssertNil(prior.modulePaths)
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
        let earlierContext = try JSONDecoder().decode(
            RustModules.RevisionContext.self, from: Data(#"{"modules":{},"libraryNames":{}}"#.utf8)
        )
        XCTAssertNil(earlierContext.targetPackages)
        XCTAssertNil(earlierContext.libraryRoots)
    }

    /// `use trace::trace;` binds a function or a macro of the crate `trace` far more often than a module, and only a
    /// module can be a path's qualifier. Without evidence of a module the qualifier keeps naming the crate; the bare
    /// name still expands, and so does an alias that reuses its target's head.
    func testSelfNamedImportLeavesAQualifierAlone() {
        let binding = RustModules.Import(path: ["trace", "trace"], local: "trace")
        let qualifier = RustModules.expandImports(["trace", "Span"], imports: [binding], qualifier: true)
        XCTAssertEqual(qualifier?.path, ["trace", "Span"])
        XCTAssertEqual(qualifier?.expanded, false)
        let name = RustModules.expandImports(["trace"], imports: [binding], qualifier: false)
        XCTAssertEqual(name?.path, ["trace", "trace"])

        let alias = RustModules.Import(path: ["net", "tcp"], local: "net")
        let aliased = RustModules.expandImports(["net", "connect"], imports: [alias], qualifier: true)
        XCTAssertEqual(aliased?.path, ["net", "tcp", "connect"])
        let single = RustModules.Import(path: ["trace"], local: "trace", absolute: true)
        let external = RustModules.expandImports(["trace", "Span"], imports: [single], qualifier: true)
        XCTAssertEqual(external?.path, ["trace", "Span"])
        XCTAssertEqual(external?.absolute, true)
    }

    /// The revision's modules are the evidence: the qualifier expands when the crate declares a module of its own
    /// name, in a block or in a file, and not when it declares only a function of that name.
    func testSelfNamedImportExpandsAQualifierWhenTheCrateDeclaresThatModule() {
        let library = "crates/trace/src/lib.rs"
        let app = RustModules.Module(crate: "app/src/main.rs", path: [])
        let imports = [RustModules.Import(path: ["trace", "trace"], local: "trace")]
        func owners(_ source: String, absolute: Bool = false) -> Set<RustModules.Module> {
            let uses = imports.map { binding -> RustModules.Import in
                var binding = binding
                binding.absolute = absolute
                return binding
            }
            return index([library: source, "app/src/main.rs": "use trace::trace;\nfn main() {}"])
                .qualifierModules(["trace"], from: app, imports: uses, absolute: false)
        }
        XCTAssertEqual(owners("pub fn trace() {}\npub fn emit() {}"), [.init(crate: library, path: [])])
        XCTAssertEqual(owners("pub fn trace() {}", absolute: true), [.init(crate: library, path: [])])
        XCTAssertEqual(owners("pub mod trace { pub fn emit() {} }"), [.init(crate: library, path: ["trace"])])
        XCTAssertEqual(owners("pub mod trace;", absolute: true), [.init(crate: library, path: ["trace"])])
    }
}
