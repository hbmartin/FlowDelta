@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust 2015 paths that start with `::` and name a module that a glob of the crate root brings in, after PR #103: a
/// glob reads only the modules its source exposes to the root, and one glob or named import of the root can read a
/// module that another of its globs brings in.
final class PR103RustRootGlobTests: XCTestCase, RustResolutionFixtures {
    /// The root globs both `left` and `right`, and each declares an `x`, but `left`'s is private, so only `right`'s
    /// reaches the root, whether `right` declares it, re-exports it by `pub use` or brings it in by a `pub` glob of
    /// its own. `::x` so names only what `right` exposes, and the named import of `::x::helper` and the glob of `::x`
    /// reach the `helper` there, as Cargo runs them, never `left::x::helper`. Where `right::x` re-exports `helper`
    /// from `real`, the glob reaches it, while the named import is left unresolved, as a named import of a function
    /// that a module re-exports is in every edition.
    func testARootGlobReadsOnlyTheModulesItsSourceExposes() throws {
        let variants: [(right: String, named: String, globbed: String)] = [
            ("pub mod x { pub use ::real::helper; }", "?helper -", "real.helper direct"),
            ("pub mod x { pub fn helper() {} }", "right.x.helper direct", "right.x.helper direct"),
            (
                "pub mod imp { pub fn helper() {} }\npub use self::imp as x;",
                "right.imp.helper direct",
                "right.imp.helper direct"
            ),
            (
                "mod imp { pub mod x { pub fn helper() {} } }\npub use self::imp::*;",
                "right.imp.x.helper direct",
                "right.imp.x.helper direct"
            )
        ]
        for (right, named, globbed) in variants {
            let report = try analyzeRust([
                "src/lib.rs": """
                use ::left::*;
                use ::right::*;
                mod left {
                    mod x { pub fn helper() {} }
                }
                mod right {
                    \(right)
                }
                mod real { pub fn helper() {} }
                mod named {
                    use ::x::helper;
                    pub fn call() { helper() }
                }
                mod globbed {
                    use ::x::*;
                    pub fn call() { helper() }
                }
                """
            ], editions: ["src": 2015])
            XCTAssertEqual(
                callEdges(in: report, from: ["globbed.call", "named.call"]),
                ["globbed.call -> \(globbed) added", "named.call -> \(named) added"],
                right
            )
        }
    }

    /// The root's glob of `::middle` reads the module that its glob of `::outer` brings in, and `outer::middle`
    /// exposes `inner` to the whole crate, so the named import, the glob and the direct path through `::inner` each
    /// reach `outer::middle::inner::helper`, as Cargo runs them.
    func testARootGlobReadsTheModuleAnotherRootGlobBringsIn() throws {
        let report = try analyzeRust([
            "src/lib.rs": """
            use ::outer::*;
            use ::middle::*;
            mod outer {
                pub mod middle {
                    pub(crate) mod inner { pub fn helper() {} }
                }
            }
            mod named {
                use ::inner::helper;
                pub fn call() { helper() }
            }
            mod globbed {
                use ::inner::*;
                pub fn call() { helper() }
            }
            mod direct {
                pub fn call() { ::inner::helper() }
            }
            """
        ], editions: ["src": 2015])
        let callers = ["direct.call", "globbed.call", "named.call"]
        XCTAssertEqual(
            callEdges(in: report, from: Set(callers)),
            callers.map { "\($0) -> outer.middle.inner.helper direct added" }
        )
    }

    /// The root's named import of `::middle::inner` reads the module that its glob of `::outer` brings in, and its
    /// glob of `::alias` reads that import, so `::leaf` names `outer::middle::inner::leaf`, and the named import and
    /// the direct path each reach its `helper`, as Cargo runs them.
    func testARootGlobReadsANamedImportOfAModuleAnotherRootGlobBringsIn() throws {
        let report = try analyzeRust([
            "src/lib.rs": """
            use ::outer::*;
            use ::middle::inner as alias;
            use ::alias::*;
            mod outer {
                pub mod middle {
                    pub mod inner {
                        pub mod leaf { pub fn helper() {} }
                    }
                }
            }
            mod caller {
                use ::leaf::helper;
                pub fn named() { helper() }
                pub fn direct() { ::leaf::helper() }
            }
            """
        ], editions: ["src": 2015])
        let callers = ["caller.direct", "caller.named"]
        XCTAssertEqual(
            callEdges(in: report, from: Set(callers)),
            callers.map { "\($0) -> outer.middle.inner.leaf.helper direct added" }
        )
    }

    /// The modules that the root globs read re-export each other under new names, and `a` re-exports the root's own
    /// `::x`, which Rust rejects. Reading `::x` through the globs, and `::c` and `::d` on the way, ends rather than
    /// recursing, and leaves the call unresolved.
    func testRootGlobsThatReExportEachOtherEnd() throws {
        let report = try analyzeRust([
            "src/lib.rs": """
            use ::a::*;
            use ::b::*;
            use ::c::*;
            mod a { pub use ::b as c; pub use ::x; }
            mod b { pub use ::a as d; pub use ::d::*; }
            mod sub {
                use ::x::helper;
                pub fn call() { helper() }
            }
            """
        ], editions: ["src": 2015])
        XCTAssertEqual(callEdges(in: report, from: ["sub.call"]), ["sub.call -> ?helper - added"])
    }

    /// The visibility of each `mod` item, inline or not, survives a saved revision context. An earlier encoding,
    /// which records none, still decodes, with every module's visibility unknown.
    func testModuleVisibilitiesSurviveSavedContext() throws {
        let text = "pub mod a {}\nmod b;\npub(crate) mod c { pub(super) mod d {} }\n"
        let facts = try XCTUnwrap(RustModules.moduleDeclarations(in: text))
        let decoded = try JSONDecoder().decode(RustModules.ModuleDeclarations.self, from: JSONEncoder().encode(facts))
        XCTAssertEqual(decoded, facts)
        XCTAssertEqual(Set(decoded.moduleVisibilities ?? []), [
            .init(path: ["a"], visibility: .unrestricted),
            .init(path: ["b"], visibility: .restricted(["self"])),
            .init(path: ["c"], visibility: .restricted(["crate"])),
            .init(path: ["c", "d"], visibility: .restricted(["super"]))
        ])
        let legacy = #"{"external":[["b"]],"declared":[["a"],["b"]]}"#
        let prior = try JSONDecoder().decode(RustModules.ModuleDeclarations.self, from: Data(legacy.utf8))
        XCTAssertNil(prior.moduleVisibilities)
    }
}
