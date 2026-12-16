@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #98: extern crate bindings, preludes where code is written, 2015 crate-root aliases and
/// the inclusion of a shared impl that reaches the receiver.
final class PR98RustResolutionTests: XCTestCase, RustResolutionFixtures {
    /// `extern crate dep as external;` binds `external` to the dependency `dep` in every edition, whatever module
    /// named `dep` the crate root declares, so the calls through the alias reach the dependency's `helper`, as Cargo
    /// builds them. A plain `extern crate dep;` in a module binds `dep` there to the dependency too.
    func testAnExternCrateNamesTheDependencyNotARootModule() throws {
        for edition in [2015, 2018] {
            let report = try analyzeRust([
                "dep/src/lib.rs": "pub fn helper() {}\n",
                "pkg/src/lib.rs": """
                extern crate dep as external;
                use external::helper;
                mod dep { pub fn helper() {} }
                fn aliased() { external::helper() }
                fn imported() { helper() }
                mod m {
                    extern crate dep;
                    fn plain() { dep::helper() }
                }
                """
            ], editions: ["pkg/src": edition])
            let edges = callEdges(in: report, from: ["aliased", "imported", "m.plain"])
            let expected = ["aliased", "imported", "m.plain"].map { "\($0) -> helper direct added" }
            XCTAssertEqual(edges, expected, "\(edition)")
        }
    }

    /// Code in a file compiles only where that file is the module, so a file that marks its own top with
    /// `#![no_implicit_prelude]`, or that only marked items bring in, has no implicit prelude whatever an inline
    /// alternate of the module says, and the call reaches the local `Dup::clone`, as Cargo builds it. Code in an
    /// unmarked file that an unmarked item brings in keeps the prelude however a marked inline alternate reads, so
    /// `Clone::clone` and `Dup::clone` both apply and the call has no single target.
    func testCodeInAFileKeepsThatFilesPreludeMarker() throws {
        let marked = [
            [
                "src/lib.rs": "#[cfg(unix)]\nmod m;\n#[cfg(not(unix))]\nmod m {}",
                "src/m.rs": "#![no_implicit_prelude]\n\(Self.dupBody)"
            ],
            [
                "src/lib.rs": "#[cfg(unix)]\n#[no_implicit_prelude]\nmod m;\n#[cfg(not(unix))]\nmod m {}",
                "src/m.rs": Self.dupBody
            ]
        ]
        for files in marked {
            let edges = try cloneEdges(files, from: "copy")
            XCTAssertEqual(edges, ["copy -> <Token as Dup>.clone receiver added"], "\(files)")
        }
        let unmarked = [
            "src/lib.rs": "#[cfg(unix)]\nmod m;\n#[cfg(not(unix))]\n#[no_implicit_prelude]\nmod m {}",
            "src/m.rs": Self.dupBody
        ]
        XCTAssertEqual(try cloneEdges(unmarked, from: "copy"), ["copy -> ?clone - added"])
    }

    /// Code in an inline body compiles only where that body is the module, so the body's own marker decides its
    /// prelude, whatever the file of a bodiless alternate says: the marked body reaches `Dup::clone` and the unmarked
    /// one has no single target.
    func testCodeInAnInlineBodyKeepsThatBodysPreludeMarker() throws {
        let marked = [
            "src/lib.rs": "#[cfg(unix)]\nmod m {\n#![no_implicit_prelude]\n\(Self.dupBody)\n}\n#[cfg(not(unix))]\nmod m;",
            "src/m.rs": "#![cfg(not(unix))]"
        ]
        XCTAssertEqual(try cloneEdges(marked, from: "m.copy"), ["m.copy -> m.<Token as Dup>.clone receiver added"])
        let unmarked = [
            "src/lib.rs": "#[cfg(unix)]\nmod m {\n\(Self.dupBody)\n}\n#[cfg(not(unix))]\nmod m;",
            "src/m.rs": "#![cfg(not(unix))]\n#![no_implicit_prelude]"
        ]
        XCTAssertEqual(try cloneEdges(unmarked, from: "m.copy"), ["m.copy -> ?clone - added"])
    }

    /// A module body that declares a local `Dup` with a `clone` that borrows, implements it for the root's `Token`,
    /// which implements `Clone` too, and calls `clone` on a `Token`.
    private static let dupBody = """
    use crate::Token;
    trait Dup { fn clone(&self) -> Token; }
    impl Dup for Token { fn clone(&self) -> Token { Token } }
    fn copy(x: Token) -> Token { x.clone() }
    """
}
