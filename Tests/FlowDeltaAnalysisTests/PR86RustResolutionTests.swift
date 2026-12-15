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
}
