@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust method scope after PR #86: the builtin prelude under unknown globs, files that several crates compile,
/// re-exports between dependency paths, imports that inner blocks shadow, and the tokio prelude.
final class PR86RustResolutionTests: XCTestCase {
    /// An unknown dependency prelude does not take std's `Clone` out of method scope. If it exported `Dup`, the call
    /// would be ambiguous and would not compile, so the only edge is to `Clone`'s method.
    func testAnUnknownPreludeKeepsTheStandardCloneEdge() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\n"),
            ("src/a.rs", .rust, "", """
            use dep::prelude::*;
            use crate::b::Token;
            fn copy(t: Token) -> Token { t.clone() }
            """),
            ("src/b.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            impl dep::ops::Dup for Token { fn clone(&self) -> Self { Token } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["copy"]), [
            "copy -> <Token as Clone>.clone receiver added"
        ])
    }

    func testAnUnknownPreludeLeavesTheStandardCloneInScope() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\n"),
            ("src/a.rs", .rust, "", """
            use dep::prelude::*;
            use crate::b::Token;
            fn copy(t: Token) -> Token { t.clone() }
            """),
            ("src/b.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["copy"]), [
            "copy -> <Token as Clone>.clone receiver added"
        ])
    }

    /// A file that a library and a binary both compile calls each crate's own trait through the same impl.
    func testASharedModuleCallsTheTraitOfEachCrateThatCompilesIt() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "pub trait Store { fn fetch(&self) -> u8; }\nmod shared;\n"),
            ("src/main.rs", .rust, "", "pub trait Store { fn fetch(&self) -> u8; }\nmod shared;\nfn main() {}\n"),
            ("src/shared.rs", .rust, "", """
            use crate::Store;
            pub struct Mem;
            impl Store for Mem { fn fetch(&self) -> u8 { 1 } }
            fn call(m: Mem) -> u8 { m.fetch() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["call"]), [
            "call -> <Mem as Store>.fetch receiver added"
        ])
    }

    /// A dependency can re-export a trait at its root or from a prelude, whichever of the two paths the impl and the
    /// import each write.
    func testARootOrPreludePathCanNameATraitFromAnyModuleOfTheDependency() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod model {
            pub struct W;
            impl dep::Widget for W { fn render_widget(&self) {} }
            pub struct X;
            impl dep::internal::Ops for X { fn operate(&self) {} }
        }
        pub mod widget_user {
            use crate::model::W;
            use dep::widgets::Widget;
            fn draw(w: W) { w.render_widget(); }
        }
        pub mod ops_user {
            use crate::model::X;
            use dep::prelude::Ops;
            fn run(x: X) { x.operate(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["widget_user.draw", "ops_user.run"]), [
            "ops_user.run -> model.<X as dep::internal::Ops>.operate receiver added",
            "widget_user.draw -> model.<W as dep::Widget>.render_widget receiver added"
        ])
    }
}
