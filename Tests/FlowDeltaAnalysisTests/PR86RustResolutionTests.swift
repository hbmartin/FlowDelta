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
}
