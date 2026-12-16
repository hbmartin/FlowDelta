@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #102: chains of 2015 crate-root imports, shared `#[path]` files a crate includes twice,
/// and the prelude markers of alternate module files.
final class PR102RustResolutionTests: XCTestCase, RustResolutionFixtures {
    /// In Rust 2015 the root's `use ::x::x;` binds the function `inner::x::x` while its glob brings the module
    /// `inner::x` in, so `::x` names that module in `sub`, and reading the root's import of `x` through itself ends
    /// rather than recursing. `x()` reaches `inner::x::x` and `sub::call` reaches `inner::x::helper`, as Cargo builds
    /// them.
    func testARootImportThatNamesItselfEnds() throws {
        let report = try analyzeRust([
            "src/lib.rs": """
            use ::x::x;
            pub use crate::inner::*;
            mod inner {
                pub mod x {
                    pub fn x() {}
                    pub fn helper() {}
                }
            }
            mod sub {
                use ::x::helper;
                pub fn call() { helper(); }
            }
            pub fn call() { x(); sub::call(); }
            """
        ], editions: ["src": 2015])
        XCTAssertEqual(callEdges(in: report, from: ["call", "sub.call"]), [
            "call -> inner.x.x direct added",
            "call -> sub.call direct added",
            "sub.call -> inner.x.helper direct added"
        ])
    }

    /// A Rust 2015 root with many globs whose paths start with `::` reads each of them once for a name, rather than
    /// reading the others again through each one, so a path through the root that no glob resolves ends promptly,
    /// and `::x` still reaches the module that the one resolvable glob brings in.
    func testManyRootGlobsAreReadOnceEach() throws {
        let globs = (0 ..< 12).map { "use ::m\($0)::*;" }.joined(separator: "\n")
        let report = try analyzeRust([
            "src/lib.rs": """
            \(globs)
            pub use crate::inner::*;
            mod inner { pub mod x { pub fn helper() {} } }
            mod sub {
                use ::x::helper;
                use ::missing::other;
                pub fn call() { helper(); other(); }
            }
            """
        ], editions: ["src": 2015])
        XCTAssertEqual(callEdges(in: report, from: ["sub.call"]), [
            "sub.call -> ?other - added",
            "sub.call -> inner.x.helper direct added"
        ])
    }

    /// A library includes one file as two modules by `#[path]`. In `a`, `super::other::Token` names the library's
    /// `Token` and `super::Trait` its `Fetch`, which is in scope at the call; in `b`, both name other items. The
    /// inclusion in `a` reaches the receiver's type, so its by-value `fetch` comes before the inherent `fetch` that
    /// borrows, as Cargo builds it, whatever trait the inclusion in `b` implements for its own `Token`, and whatever
    /// module of the library declares the type. In `c`, where only `b`'s `Trait` is in scope, that inclusion names
    /// another type, so the call reaches the inherent `fetch`.
    func testTheInclusionThatReachesTheReceiverInItsOwnCrateDecidesTheTraitInScope() throws {
        for types in ["other", "types"] {
            let report = try analyzeMembers(Self.sharedInclusion(types: types))
            let expected = [
                "c.run -> \(types).Token.fetch receiver added",
                "run -> <Token as super::Trait>.fetch receiver added"
            ]
            XCTAssertEqual(callEdges(in: report, from: ["run", "c.run"]), expected, types)
        }
    }

    /// A binary includes one file as two modules by `#[path]`, as in
    /// `PR98RustResolutionTests.testTheInclusionThatReachesTheReceiverDecidesTheTraitInScope`, but its library
    /// declares `Token` in `types` rather than at a path that the shared file's own module would also spell. The
    /// inclusion that names the library's type still makes the impl a candidate for it, and its by-value `fetch`
    /// comes first, as Cargo builds it.
    func testAnInclusionNamesTheReceiverWhereverItsCrateDeclaresIt() throws {
        let report = try analyzeMembers([
            ("pkg/src/lib.rs", .rust, "", """
            pub mod types {
                pub struct Token;
                impl Token { pub fn fetch(&self) {} }
            }
            """),
            ("pkg/src/main.rs", .rust, "", """
            mod a;
            mod b;
            pub trait Fetch { fn fetch(self); }
            fn run(x: pkg::types::Token) { x.fetch() }
            fn main() {}
            """),
            ("pkg/src/a.rs", .rust, "", """
            pub mod other { pub use pkg::types::Token; }
            pub use crate::Fetch as Trait;
            #[path = "shared.rs"]
            mod imp;
            """),
            ("pkg/src/b.rs", .rust, "", """
            pub mod other { pub struct Token; }
            pub trait Trait { fn fetch(self); }
            #[path = "shared.rs"]
            mod imp;
            """),
            ("pkg/src/shared.rs", .rust, "", """
            impl super::Trait for super::other::Token { fn fetch(self) {} }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> <Token as super::Trait>.fetch receiver added"])
    }

    /// In Rust 2015 `::b` starts at the crate root, where `use ::a as b;` binds what the root's `use crate::real as
    /// a;` binds, so each of the named import, the absolute path and the glob through `::b` reaches `real::helper`.
    func testAChainOfRootAliasesReachesItsModule() throws {
        let report = try analyzeRust([
            "src/lib.rs": """
            use crate::real as a;
            use ::a as b;
            mod real { pub fn helper() {} }
            mod caller {
                use ::b::helper;
                pub fn named() { helper() }
                pub fn direct() { ::b::helper() }
            }
            mod globber {
                use ::b::*;
                pub fn globbed() { helper() }
            }
            """
        ], editions: ["src": 2015])
        let callers = ["caller.named", "caller.direct", "globber.globbed"]
        XCTAssertEqual(
            callEdges(in: report, from: Set(callers)),
            callers.sorted().map { "\($0) -> real.helper direct added" }
        )
    }

    /// Alternate declarations of `m` load distinct files by `#[path]`, and `#[no_implicit_prelude]` marks only the
    /// one that loads `marked.rs`. Code in that file compiles only where that declaration does, so it has no
    /// implicit prelude whatever the other declaration says, and the call reaches the local `Dup::clone`, as Cargo
    /// builds it. Code in `unmarked.rs` keeps the prelude however the marked alternate reads, so `Clone::clone` and
    /// `Dup::clone` both apply and the call has no single target, as in a file that both alternates load.
    func testAnAlternateFileKeepsItsOwnDeclarationsPreludeMarker() throws {
        let marked = try cloneEdges([
            "src/lib.rs": Self.alternatePaths,
            "src/marked.rs": Self.dupBody,
            "src/unmarked.rs": "pub fn other() {}\n"
        ], from: "copy")
        XCTAssertEqual(marked, ["copy -> <Token as Dup>.clone receiver added"])
        let unmarked = try cloneEdges([
            "src/lib.rs": Self.alternatePaths,
            "src/marked.rs": "pub fn other() {}\n",
            "src/unmarked.rs": Self.dupBody
        ], from: "copy")
        XCTAssertEqual(unmarked, ["copy -> ?clone - added"])
        let shared = try cloneEdges([
            "src/lib.rs": Self.alternatePaths.replacingOccurrences(of: "unmarked.rs", with: "marked.rs"),
            "src/marked.rs": Self.dupBody
        ], from: "copy")
        XCTAssertEqual(shared, ["copy -> ?clone - added"])
    }

    /// Which file each alternate declaration loads, and whether it is marked, survive a saved revision context. An
    /// earlier encoding, which lists no item's `#[path]` among the prelude attributes, still decodes, and there an
    /// unmarked alternate leaves every file of the module unmarked, as before.
    func testAlternateFilesPreludeMarkersSurviveSavedContext() throws {
        let facts = try XCTUnwrap(RustModules.moduleDeclarations(in: Self.alternatePaths))
        let decoded = try JSONDecoder().decode(RustModules.ModuleDeclarations.self, from: JSONEncoder().encode(facts))
        XCTAssertEqual(decoded, facts)
        let root = RustModules.ModuleFile(root: "src/lib.rs")
        let children = root.children(in: decoded).map { "\($0.module) \($0.files.map(\.path)) \($0.marked)" }
        XCTAssertEqual(children, [#"["m"] ["src/marked.rs"] true"#, #"["m"] ["src/unmarked.rs"] false"#])
        let legacy = """
        {"external":[["m"],["m"]],"declared":[["m"],["m"]],
         "modulePaths":[{"module":["m"],"path":"marked.rs"},{"module":["m"],"path":"unmarked.rs"}],
         "prelude":{"noStd":false,"noImplicitPrelude":[["m"]],"unmarkedExternal":[["m"]]}}
        """
        let prior = try JSONDecoder().decode(RustModules.ModuleDeclarations.self, from: Data(legacy.utf8))
        XCTAssertNil(prior.prelude?.markedPaths)
        XCTAssertEqual(root.children(in: prior).map(\.marked), [false, false])
    }

    /// Alternate declarations of `m`, gated by opposite configuration predicates, that load `marked.rs` and
    /// `unmarked.rs` by `#[path]`, where `#[no_implicit_prelude]` marks the first.
    private static let alternatePaths = """
    #[cfg(unix)]
    #[path = "marked.rs"]
    #[no_implicit_prelude]
    mod m;
    #[cfg(not(unix))]
    #[path = "unmarked.rs"]
    mod m;
    """

    /// A module body that declares a local `Dup` with a `clone` that borrows, implements it for the root's `Token`,
    /// which implements `Clone` too, and calls `clone` on a `Token`.
    private static let dupBody = """
    use crate::Token;
    trait Dup { fn clone(&self) -> Token; }
    impl Dup for Token { fn clone(&self) -> Token { Token } }
    pub fn copy(x: Token) -> Token { x.clone() }
    """

    /// A library whose modules `a` and `b` each include `shared.rs`, which implements `super::Trait` for
    /// `super::other::Token`: in `a` the library's `Fetch` for its `Token` in the module `types`, which has an
    /// inherent `fetch` that borrows, and in `b` its own `Trait` for its own `Token`. The root's `run` calls `fetch`
    /// on the library's `Token`, as does `c::run`, which imports `b`'s `Trait` instead of naming `Fetch`.
    private static func sharedInclusion(types: String) -> [MemberSource] {
        [
            ("src/lib.rs", .rust, "", """
            mod a;
            mod b;
            pub trait Fetch { fn fetch(self); }
            pub mod \(types) {
                pub struct Token;
                impl Token { pub fn fetch(&self) {} }
            }
            pub fn run(x: \(types)::Token) { x.fetch() }
            mod c {
                use crate::b::Trait;
                pub fn run(x: crate::\(types)::Token) { x.fetch() }
            }
            """),
            ("src/a.rs", .rust, "", """
            pub mod other { pub use crate::\(types)::Token; }
            pub use crate::Fetch as Trait;
            #[path = "shared.rs"]
            mod implementation;
            """),
            ("src/b.rs", .rust, "", """
            pub mod other { pub struct Token; }
            pub trait Trait { fn fetch(self); }
            #[path = "shared.rs"]
            mod implementation;
            """),
            ("src/shared.rs", .rust, "", "impl super::Trait for super::other::Token { fn fetch(self) {} }\n")
        ]
    }
}
