@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust dot-call scope after PR #89: each crate that compiles a shared file finds its own impls, a by-value candidate
/// that an earlier autoref step reaches beats an exactly visible prelude trait, and the prelude whose traits stay in
/// scope is the one the caller's crate, module and edition actually inject.
final class PR89RustScopeTests: XCTestCase {
    /// A dependency prelude may bring in `Dup`, whose `clone` takes `self` by value. Rust probes the owned receiver
    /// before its borrow, whatever trait each method comes from, so `Dup::clone` wins over `Clone::clone(&self)`.
    func testAByValueCandidateBeatsAnExactlyVisiblePreludeTraitThatTakesABorrow() throws {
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
            impl dep::Dup for Token { fn clone(self) -> Token { Token } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["copy"]), [
            "copy -> <Token as dep::Dup>.clone receiver added"
        ])
    }

    /// When the exactly visible prelude trait's method is reached first, as by a borrowed receiver, it stays the
    /// only candidate.
    func testAnExactlyVisiblePreludeTraitKeepsAReceiverItReachesFirst() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\n"),
            ("src/a.rs", .rust, "", """
            use dep::prelude::*;
            use crate::b::Token;
            fn copy(t: &Token) -> Token { t.clone() }
            """),
            ("src/b.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            impl dep::Dup for Token { fn clone(self) -> Token { Token } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["copy"]), [
            "copy -> <Token as Clone>.clone receiver added"
        ])
    }
}
