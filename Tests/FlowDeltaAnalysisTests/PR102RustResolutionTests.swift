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
