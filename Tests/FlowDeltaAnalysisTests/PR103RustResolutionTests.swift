@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #103: the type arguments of the inclusions of a shared `#[path]` impl.
final class PR103RustResolutionTests: XCTestCase, RustResolutionFixtures {
    /// A library includes one file as two modules by `#[path]`, and in `a` it implements the library's `Fetch` for
    /// `Token<u8>`, while `Token<u16>` has an inherent `fetch` that borrows. That impl is none of `Token<u16>`'s, so
    /// `fetch` on a `Token<u16>` reaches the inherent method, and on a `Token<u8>` the trait's by-value method, as
    /// Cargo builds them. So it goes for the library's own types `A` and `B` in place of `u8` and `u16`. An impl for
    /// `Token<T>` with its own `T` is one of `Token<u16>`'s, and its by-value method comes first there too.
    func testASharedImplForOtherTypeArgumentsIsNoneOfTheReceivers() throws {
        let concrete = try analyzeMembers(Self.genericInclusion(impl: "", type: "Token<u8>"))
        XCTAssertEqual(callEdges(in: concrete, from: ["run", "run8"]), [
            "run -> types.Token<u16>.fetch receiver added",
            "run8 -> <Token<u8> as super::Trait>.fetch receiver added"
        ])
        let nominal = try analyzeMembers(
            Self.genericInclusion(impl: "", type: "Token<crate::types::A>", own: "B", other: "A")
        )
        XCTAssertEqual(callEdges(in: nominal, from: ["run", "run8"]), [
            "run -> types.Token<B>.fetch receiver added",
            "run8 -> <Token<crate::types::A> as super::Trait>.fetch receiver added"
        ])
        let generic = try analyzeMembers(Self.genericInclusion(impl: "<T>", type: "Token<T>"))
        XCTAssertEqual(callEdges(in: generic, from: ["run", "run8"]), [
            "run -> <Token as super::Trait>.fetch receiver added",
            "run8 -> <Token as super::Trait>.fetch receiver added"
        ])
    }

    /// A library whose modules `a` and `b` each include `shared.rs`, which implements `super::Trait` for
    /// `super::other::<type>`: in `a` the library's `Fetch` for its generic `Token`, whose `Token<own>` has an
    /// inherent `fetch` that borrows, and in `b` its own `Trait` for its own `Token`. The root calls `fetch` on a
    /// `Token<own>` in `run` and on a `Token<other>` in `run8`, where `own` and `other` are primitives or the types
    /// `A` and `B` that the library's `types` declares and its root imports.
    private static func genericInclusion(
        impl parameters: String, type: String, own: String = "u16", other: String = "u8"
    ) -> [MemberSource] {
        [
            ("src/lib.rs", .rust, "", """
            mod a;
            mod b;
            use types::{A, B};
            pub trait Fetch { fn fetch(self); }
            pub mod types {
                pub struct A;
                pub struct B;
                pub struct Token<T>(pub T);
                impl Token<\(own)> { pub fn fetch(&self) {} }
            }
            pub fn run(x: types::Token<\(own)>) { x.fetch() }
            pub fn run8(x: types::Token<\(other)>) { x.fetch() }
            """),
            ("src/a.rs", .rust, "", """
            pub mod other { pub use crate::types::Token; }
            pub use crate::Fetch as Trait;
            #[path = "shared.rs"]
            mod implementation;
            """),
            ("src/b.rs", .rust, "", """
            pub mod other { pub struct Token<T>(pub T); }
            pub trait Trait { fn fetch(self); }
            #[path = "shared.rs"]
            mod implementation;
            """),
            (
                "src/shared.rs",
                .rust,
                "",
                "impl\(parameters) super::Trait for super::other::\(type) { fn fetch(self) {} }\n"
            )
        ]
    }
}
