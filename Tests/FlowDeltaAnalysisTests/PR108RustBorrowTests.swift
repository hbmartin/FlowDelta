@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #108: where a receiver's type arguments are read when the receiver borrows a binding or
/// a binding copies another.
final class PR108RustBorrowTests: XCTestCase {
    /// The impl that `a` includes for `&Token<A>` is none of a borrowed `Token<B>`'s, as the signature that writes
    /// `B` says, so `(&x).fetch()`, `let y = &x; y.fetch()` and a copy of a `&Token<B>` parameter reach the inherent
    /// `fetch` of `Token<B>`, whether it takes `self` or `&self`, as Cargo builds it (`inherent B`), while the same
    /// calls on a `Token<A>` reach the impl's by-value `fetch`, which comes first (`trait A`).
    func testABorrowOrACopyKeepsWhereTheReceiversTypeIsWritten() throws {
        let lines = """
        pub fn borrowed(x: types::Token<B>) -> &'static str { (&x).fetch() }
        pub fn bound(x: types::Token<B>) -> &'static str { let y = &x; y.fetch() }
        pub fn copied(x: &types::Token<B>) -> &'static str { let y = x; y.fetch() }
        pub fn borrowed_a(x: types::Token<A>) -> &'static str { (&x).fetch() }
        pub fn bound_a(x: types::Token<A>) -> &'static str { let y = &x; y.fetch() }
        pub fn copied_a(x: &types::Token<A>) -> &'static str { let y = x; y.fetch() }
        """
        let trait = "<&Token<crate::types::A> as super::Trait>.fetch receiver added"
        let callers: Set = ["borrowed", "bound", "copied", "borrowed_a", "bound_a", "copied_a"]
        let expected = [
            "borrowed -> types.Token<B>.fetch receiver added",
            "borrowed_a -> \(trait)",
            "bound -> types.Token<B>.fetch receiver added",
            "bound_a -> \(trait)",
            "copied -> types.Token<B>.fetch receiver added",
            "copied_a -> \(trait)"
        ]
        for receiver in ["self", "&self"] {
            let report = try analyzeMembers(Self.sharedImpl(receiver: receiver, lines: lines))
            XCTAssertEqual(callEdges(in: report, from: callers), expected, receiver)
        }
    }

    /// A library whose modules `a` and `b` each include `shared.rs`, which implements `super::Trait` for
    /// `&super::other::Token<crate::types::A>`: in `a` the library's `Fetch` for its generic `Token`, which has an
    /// inherent `fetch` that takes `receiver` for `Token<B>`, and in `b` its own `Trait` for its own `Token`. Each
    /// type is `Copy`, and the root imports the library's `A` and `B` and ends with `lines`.
    private static func sharedImpl(receiver: String, lines: String) -> [MemberSource] {
        [
            ("src/lib.rs", .rust, "", """
            mod a;
            mod b;
            use types::{A, B};
            pub trait Fetch { fn fetch(self) -> &'static str; }
            pub mod types {
                #[derive(Clone, Copy)] pub struct A;
                #[derive(Clone, Copy)] pub struct B;
                #[derive(Clone, Copy)] pub struct Token<T>(pub T);
                impl Token<B> { pub fn fetch(\(receiver)) -> &'static str { "inherent B" } }
            }
            \(lines)
            """),
            ("src/a.rs", .rust, "", """
            pub mod other { pub use crate::types::Token; }
            pub use crate::Fetch as Trait;
            #[path = "shared.rs"]
            mod implementation;
            """),
            ("src/b.rs", .rust, "", """
            pub mod other { pub struct Token<T>(pub T); }
            pub trait Trait { fn fetch(self) -> &'static str; }
            #[path = "shared.rs"]
            mod implementation;
            """),
            ("src/shared.rs", .rust, "", """
            impl super::Trait for &super::other::Token<crate::types::A> { fn fetch(self) -> &'static str { "trait A" } }
            """)
        ]
    }
}
