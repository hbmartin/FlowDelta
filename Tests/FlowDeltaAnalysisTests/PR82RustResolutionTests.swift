@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust trait identities after PR #82: dependency globs and the builtin prelude, traits without an identity, files
/// that several crates compile, and dependency re-exports.
final class PR82RustResolutionTests: XCTestCase {
    /// A glob of a dependency the tables do not describe leaves the builtin prelude's traits as they are, so a dot
    /// call reaches across files in both directions.
    func testAnUnknownDependencyGlobKeepsThePreludeTraitsStandard() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\n"),
            ("src/a.rs", .rust, "", """
            use rayon::prelude::*;
            use crate::b::Token;
            pub struct Counter;
            impl Iterator for Counter { type Item = u8; fn next(&mut self) -> Option<u8> { None } }
            fn copy(t: Token) -> Token { t.clone() }
            """),
            ("src/b.rs", .rust, "", """
            use crate::a::Counter;
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            fn drain(mut c: Counter) { c.next(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["drain", "copy"]), [
            "copy -> <Token as Clone>.clone receiver added",
            "drain -> <Counter as Iterator>.next receiver added"
        ])
    }

    /// A builtin bound under such a glob is the same requirement as the bound another file writes.
    func testAPreludeBoundUnderAnUnknownDependencyGlobMatchesAcrossFiles() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\npub trait Run { fn run(); }\n"),
            ("src/a.rs", .rust, "", """
            use rayon::prelude::*;
            pub struct Pick<T>(pub T);
            impl<T: Clone> Pick<T> { pub(crate) fn p_helper() {} }
            """),
            ("src/b.rs", .rust, "", """
            use crate::a::Pick;
            use crate::Run;
            impl<T: Clone> Run for Pick<T> { fn run() { Self::p_helper(); } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains("p_helper") }, [
            "<Pick as Run>.run -> Pick.p_helper receiver added"
        ])
    }
}
