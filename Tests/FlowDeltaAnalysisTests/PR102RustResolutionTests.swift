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
}
