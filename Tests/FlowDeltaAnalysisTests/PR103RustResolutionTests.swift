@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #103: the type arguments and the crates of the inclusions of a shared `#[path]` impl.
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

    /// A library includes one file as two modules by `#[path]`, and its binary includes the same file for a `Token`
    /// of its own, implementing its own `Trait`, which is in scope where the binary calls `fetch` on the library's
    /// `Token`. That impl is none of the library type's, so the call reaches the inherent `fetch`, as Cargo builds
    /// it, while the library's own call, where `Fetch` is in scope, reaches the impl that its inclusion in `a` makes.
    /// So it goes where the library includes the file only in `a`.
    func testAnotherCratesInclusionForItsOwnTypeIsNoneOfTheReceivers() throws {
        let binary: MemberSource = ("pkg/src/main.rs", .rust, "", """
        mod other { pub struct Token; }
        pub trait Trait { fn fetch(self); }
        #[path = "shared.rs"]
        mod imp;
        fn call(x: pkg::types::Token) { x.fetch() }
        fn main() {}
        """)
        let once = Self.libraryInclusion.filter { $0.path != "pkg/src/b.rs" }.map { source in
            (source.path, source.language, source.old, source.new.replacingOccurrences(of: "mod b;\n", with: ""))
        }
        let expected = [
            "call -> types.Token.fetch receiver added",
            "run -> <Token as super::Trait>.fetch receiver added"
        ]
        for library in [Self.libraryInclusion, once] {
            let report = try analyzeMembers(library + [binary])
            XCTAssertEqual(callEdges(in: report, from: ["call", "run"]), expected, "\(library.count) files")
        }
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

    /// The library `pkg`, whose modules `a` and `b` each include `shared.rs`, which implements `super::Trait` for
    /// `super::other::Token`: in `a` the library's `Fetch` for its `Token` in `types`, which has an inherent `fetch`
    /// that borrows, and in `b` its own `Trait` for its own `Token`. The root's `run` calls `fetch` on its `Token`.
    private static let libraryInclusion: [MemberSource] = [
        ("pkg/src/lib.rs", .rust, "", """
        mod a;
        mod b;
        pub trait Fetch { fn fetch(self); }
        pub mod types {
            pub struct Token;
            impl Token { pub fn fetch(&self) {} }
        }
        pub fn run(x: types::Token) { x.fetch() }
        """),
        ("pkg/src/a.rs", .rust, "", """
        pub mod other { pub use crate::types::Token; }
        pub use crate::Fetch as Trait;
        #[path = "shared.rs"]
        mod implementation;
        """),
        ("pkg/src/b.rs", .rust, "", """
        pub mod other { pub struct Token; }
        pub trait Trait { fn fetch(self); }
        #[path = "shared.rs"]
        mod implementation;
        """),
        ("pkg/src/shared.rs", .rust, "", "impl super::Trait for super::other::Token { fn fetch(self) {} }\n")
    ]
}
