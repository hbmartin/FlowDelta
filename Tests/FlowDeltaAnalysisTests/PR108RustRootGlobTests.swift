@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust 2015 paths that start with `::` and name a module that a glob of the crate root brings in, after PR #108: an
/// item of the type namespace shadows the module that its source globs only where it is declared whenever its module
/// is, and a bare `use` path of Rust 2015 starts at the crate root.
final class PR108RustRootGlobTests: XCTestCase, RustResolutionFixtures {
    /// `left` declares a struct `x` only with the feature `hide`, in each of the ways a configuration predicate can
    /// remove it: on the struct, through `cfg_attr`, on one of two inline `left` modules, or on one of two `mod`
    /// items that load `left` from distinct files. Without the feature the root's glob of `left` brings in the module
    /// `x` that `left` globs, so the named import and the glob of `::x`, which compile only without the feature, call
    /// its `helper`, as Cargo runs them. With the feature, the struct shadows the module and `::x` names nothing.
    func testATypeThatAConfigurationMayRemoveLeavesTheGlobbedModuleToTheRoot() throws {
        let nested = "mod imp { pub mod x { pub fn helper() {} } }\npub use self::imp::*;"
        let root = "mod imp { pub mod x { pub fn helper() {} } }\n"
        let alternate = "#[cfg(feature = \"hide\")]\n#[path = \"hidden.rs\"]\nmod left;\n"
            + "#[cfg(not(feature = \"hide\"))]\nmod left;\n"
        let variants: [(String, [String: String], String)] = [
            ("cfg", ["src/lib.rs": "mod left {\n#[cfg(feature = \"hide\")]\nstruct x;\n\(nested)\n}"], "left.imp"),
            (
                "cfg_attr",
                ["src/lib.rs": "mod left {\n#[cfg_attr(not(feature = \"hide\"), cfg(any()))]\nstruct x;\n\(nested)\n}"],
                "left.imp"
            ),
            ("inline", ["src/lib.rs": """
            \(root)#[cfg(feature = "hide")]
            mod left { struct x; pub use ::imp::*; }
            #[cfg(not(feature = "hide"))]
            mod left { pub use ::imp::*; }
            """], "imp"),
            ("files", [
                "src/lib.rs": root + alternate,
                "src/hidden.rs": "struct x;\npub use ::imp::*;\n",
                "src/left.rs": "pub use ::imp::*;\n"
            ], "imp")
        ]
        for (name, files, reached) in variants {
            var sources = files
            sources["src/lib.rs"] = "use ::left::*;\n" + (files["src/lib.rs"] ?? "") + "\n" + Self.gatedCallers
            let report = try analyzeRust(sources, editions: ["src": 2015])
            XCTAssertEqual(
                callEdges(in: report, from: ["globbed.call", "named.call"]),
                ["globbed.call -> \(reached).x.helper direct added", "named.call -> \(reached).x.helper direct added"],
                name
            )
        }
    }

    /// The unchanged `left.rs` declares a struct `x` beside its glob of `imp`, whose module `x` it so shadows, and
    /// only its declarations come with the revision. As saved now, they say that no predicate gates the struct, and
    /// the named import and the glob of `::x` reach no `helper`, as Cargo finds no `x` at the root. A context saved
    /// before that was recorded does not say, so the struct may be absent, and they read `left::imp::x` as before
    /// items of the type namespace shadowed.
    func testATypeOfAnEarlierEncodingMayBeAbsent() throws {
        var context = RustModules.RevisionContext()
        context.editions = ["src": 2015]
        let left = "struct x;\nmod imp;\npub use self::imp::*;\n"
        context.modules["src/left.rs"] = RustModules.moduleDeclarations(in: left)
        XCTAssertEqual(context.modules["src/left.rs"]?.conditionalTypePaths, [])
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(context)) as? [String: Any])
        var modules = try XCTUnwrap(saved["modules"] as? [String: Any])
        var declarations = try XCTUnwrap(modules["src/left.rs"] as? [String: Any])
        XCTAssertNotNil(declarations.removeValue(forKey: "conditionalTypePaths"))
        modules["src/left.rs"] = declarations
        saved["modules"] = modules
        let earlier = try JSONDecoder().decode(
            RustModules.RevisionContext.self, from: JSONSerialization.data(withJSONObject: saved)
        )
        XCTAssertNil(earlier.modules["src/left.rs"]?.conditionalTypePaths)
        let files = [
            ("src/lib.rs", "use ::left::*;\nmod left;\n" + Self.callers),
            ("src/left/imp.rs", "pub mod x { pub fn helper() {} }\n")
        ]
        for (revision, reached) in [(context, "?helper -"), (earlier, "x.helper direct")] {
            let base = RevisionIdentity("base")
            let target = RevisionIdentity("target")
            let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
                base: base,
                target: target,
                files: files.map { path, text in
                    FileComparison(
                        old: SourceSnapshot(path: path, revision: base, language: .rust, text: "")
                            .with(rustRevisionContext: revision),
                        new: SourceSnapshot(path: path, revision: target, language: .rust, text: text)
                            .with(rustRevisionContext: revision)
                    )
                }
            ))
            XCTAssertEqual(
                callEdges(in: report, from: ["globbed.call", "named.call"]),
                ["globbed.call -> \(reached) added", "named.call -> \(reached) added"]
            )
        }
    }

    /// In Rust 2015 the bare `use values::x;` in `left` names the crate root's `values::x`, not `left::values::x`.
    /// Where the root's is a struct, the import binds a type, which shadows the module `x` that `left`'s glob of `imp`
    /// brings in, so only the root's glob of `right` brings `x` in, and the named import and the glob of `::x` reach
    /// `right::x::helper`. Where the root's is a function, the import binds only a value, and they reach
    /// `left::imp::x::helper`. Cargo runs both so.
    func testABareRust2015ImportIsReadFromTheCrateRoot() throws {
        let right = "use ::right::*;\nmod right { pub mod x { pub fn helper() {} } }"
        let variants = [
            ("pub struct x;", "pub fn x() {}", right, "right"),
            ("pub fn x() {}", "pub struct x;", "", "left.imp")
        ]
        for (root, nested, other, reached) in variants {
            let report = try analyzeRust([
                "src/lib.rs": """
                use ::left::*;
                \(other)
                mod values { \(root) }
                mod left {
                    use values::x;
                    mod values { \(nested) }
                    mod imp { pub mod x { pub fn helper() {} } }
                    pub use self::imp::*;
                }
                \(Self.callers)
                """
            ], editions: ["src": 2015])
            XCTAssertEqual(
                callEdges(in: report, from: ["globbed.call", "named.call"]),
                ["globbed.call -> \(reached).x.helper direct added", "named.call -> \(reached).x.helper direct added"],
                root
            )
        }
    }

    /// The callers of `helper` through `::x` that the tests share: a named import of `::x::helper`, a glob of `::x`
    /// and a direct path.
    private static let callers = """
    mod named {
        use ::x::helper;
        pub fn call() { helper() }
    }
    mod globbed {
        use ::x::*;
        pub fn call() { helper() }
    }
    mod direct {
        pub fn call() { ::x::helper() }
    }
    """

    /// The named import and the glob of `callers`, each compiled only without the feature `hide`.
    private static let gatedCallers = """
    #[cfg(not(feature = "hide"))]
    mod named {
        use ::x::helper;
        pub fn call() { helper() }
    }
    #[cfg(not(feature = "hide"))]
    mod globbed {
        use ::x::*;
        pub fn call() { helper() }
    }
    """
}
