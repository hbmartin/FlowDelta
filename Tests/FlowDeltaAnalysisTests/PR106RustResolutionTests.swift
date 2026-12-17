@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #106: where a receiver's type arguments are read, aliases and globs among the types
/// that a shared `#[path]` impl names, and an impl whose arguments are proven to differ from the receiver's.
final class PR106RustResolutionTests: XCTestCase {
    /// A block in `shadow` imports `B` as `A`, but the parameter's `Token<A>` is written in the signature, where `A`
    /// is the library's own `A`, so the impl that `a` includes for `Token<A>` is the parameter's, and its by-value
    /// `fetch` comes before the inherent `fetch` of `Token<B>`, as Cargo builds it. So it goes for a binding whose
    /// type is written outside the block that imports `B` as `A`.
    func testAReceiverTypeIsReadWhereItsAnnotationIsWritten() throws {
        let report = try analyzeMembers(Self.sharedImpl(for: "crate::types::A", inherent: "B", lines: """
        pub fn shadow(x: types::Token<A>) { use types::B as A; let _: Option<A> = None; x.fetch() }
        pub fn annotated(y: types::Token<A>) {
            let x: types::Token<A> = y;
            { use types::B as A; let _: Option<A> = None; x.fetch() }
        }
        """))
        XCTAssertEqual(callEdges(in: report, from: ["shadow", "annotated"]), [
            "annotated -> <Token<crate::types::A> as super::Trait>.fetch receiver added",
            "shadow -> <Token<crate::types::A> as super::Trait>.fetch receiver added"
        ])
    }

    /// `make` returns a `Token<A>` of its own parameter `A`, which the library's `A` does not decide, so the impl
    /// that `a` includes for `Token<B>` may be its result's, as it is for `make(B)`, and its by-value `fetch` comes
    /// first, as Cargo builds it. So it goes for a binding of the result, for a call by the function's path, and
    /// for the result of a function of an impl with its own `A`.
    func testAGenericParameterInAReceiverTypeStaysUnknown() throws {
        let report = try analyzeMembers(Self.sharedImpl(for: "crate::types::B", inherent: "A", lines: """
        pub fn make<A>(x: A) -> types::Token<A> { types::Token(x) }
        pub fn made() { make(B).fetch() }
        pub fn bound() { let t = make(B); t.fetch() }
        pub fn path() { crate::make(B).fetch() }
        pub struct Holder<A>(pub A);
        impl<A> Holder<A> { pub fn wrap(x: A) -> types::Token<A> { types::Token(x) } }
        pub fn wrapped() { Holder::<B>::wrap(B).fetch() }
        """))
        XCTAssertEqual(callEdges(in: report, from: ["made", "bound", "path", "wrapped"]), [
            "bound -> <Token<crate::types::B> as super::Trait>.fetch receiver added",
            "bound -> make direct added",
            "made -> <Token<crate::types::B> as super::Trait>.fetch receiver added",
            "made -> make direct added",
            "path -> <Token<crate::types::B> as super::Trait>.fetch receiver added",
            "path -> make direct added",
            "wrapped -> <Token<crate::types::B> as super::Trait>.fetch receiver added",
            "wrapped -> Holder.wrap receiver added"
        ])
    }

    /// A dependency may export its own `u8`, as an alias of `u16`, and the root's glob of it then gives the root's
    /// `Token<u8>` the impl that `a` includes for `Token<u16>`, whose by-value `fetch` comes first, as Cargo builds
    /// it. So it goes for a block's glob of it, and for globs of the library's modules that export the dependency's
    /// names, by a glob or by name, while a glob of a module that has no such name leaves `u8` the primitive.
    func testAGlobThatMaySupplyAPrimitiveNameLeavesItUnknown() throws {
        let reached = "run -> <Token<u16> as super::Trait>.fetch receiver added"
        for (lines, expected) in [
            ("use dep::*;\npub fn run(x: types::Token<u8>) { x.fetch() }", reached),
            ("pub fn run(x: types::Token<u16>) { use dep::*; let y: types::Token<u8> = x; y.fetch() }", reached),
            ("mod prelude { pub use dep::*; }\nuse prelude::*;\nfn run(x: types::Token<u8>) { x.fetch() }", reached),
            ("""
            mod named { pub use dep::u8; }
            pub fn run(x: types::Token<u16>) { use named::*; let y: types::Token<u8> = x; y.fetch() }
            """, reached),
            (
                "mod plain { pub struct Other; }\nuse plain::*;\npub fn run(x: types::Token<u8>) { x.fetch() }",
                "run -> types.Token<u8>.fetch receiver added"
            )
        ] {
            let report = try analyzeMembers(Self.sharedImpl(for: "u16", inherent: "u8", lines: lines))
            XCTAssertEqual(callEdges(in: report, from: ["run"]), [expected], lines)
        }
    }

    /// The binary of `pkg` includes the library's `shared.rs`, where its `other::Token` aliases the library's
    /// `Token`, so its impl of its own by-value `Trait` there is one of the library type's, and the binary's call
    /// reaches it, as Cargo builds it, while an alias of the binary's own type is none of its. Where configuration
    /// predicates make `other::Token` either that alias or a struct of the binary, the impl is the library type's
    /// only under one of them, so Cargo reaches it under `unix` (`call: trait`) and the inherent `fetch` otherwise
    /// (`call: inherent`), and the call has no target.
    func testAnotherCratesInclusionForAnAliasOfTheReceiversTypeReachesIt() throws {
        let reached = "call -> <Token as super::Trait>.fetch receiver added"
        for (other, expected) in [
            ("pub type Token = pkg::types::Token;", reached),
            (
                "#[cfg(unix)]\npub type Token = pkg::types::Token;\n#[cfg(not(unix))]\npub struct Token;",
                "call -> ?fetch - added"
            ),
            ("pub struct Own;\npub type Token = Own;", "call -> types.Token.fetch receiver added")
        ] {
            let binary: MemberSource = ("pkg/src/main.rs", .rust, "", """
            mod other {
            \(other)
            }
            pub trait Trait { fn fetch(self); }
            #[path = "shared.rs"]
            mod imp;
            fn call(x: pkg::types::Token) { x.fetch() }
            fn main() {}
            """)
            let report = try analyzeMembers(Self.library + [binary])
            XCTAssertEqual(callEdges(in: report, from: ["call"]), [expected], other)
        }
    }

    /// The modules `a` and `b` each include `shared.rs`, which implements the library's `Fetch` for
    /// `super::other::Token<Arg>`, the root's `other::Token` that `run`'s parameter and its inherent impl spell the
    /// same way, while `a` imports `A` as `Arg`, `b` imports `C`, and the root and `other` import `B`. Neither impl
    /// of `Fetch` is `Token<B>`'s, so `run` reaches the inherent `fetch` of `Token<B>`, as Cargo builds it. So it
    /// goes for an impl of `Fetch` that one module declares, whose `Arg` is `A`.
    func testAnImplWhoseArgumentsAreProvenToDifferIsNoneOfTheReceivers() throws {
        let root = """
        pub struct A;
        pub struct B;
        pub struct C;
        pub trait Fetch { fn fetch(self); }
        pub mod other {
            use crate::B as Arg;
            pub struct Token<T>(pub T);
            impl Token<Arg> { pub fn fetch(&self) {} }
        """
        let caller = "use B as Arg;\npub fn run(x: other::Token<Arg>) { x.fetch() }\n"
        let module = """
        pub mod other { pub use crate::other::Token; }
        pub use crate::Fetch as Trait;
        pub use crate::A as Arg;
        #[path = "shared.rs"]
        mod implementation;
        """
        let shared = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\n\(root)\n}\n\(caller)"),
            ("src/a.rs", .rust, "", module),
            ("src/b.rs", .rust, "", module.replacingOccurrences(of: "crate::A as Arg", with: "crate::C as Arg")),
            ("src/shared.rs", .rust, "", """
            use super::Arg;
            impl super::Trait for super::other::Token<Arg> { fn fetch(self) {} }
            """)
        ])
        XCTAssertEqual(callEdges(in: shared, from: ["run"]), ["run -> other.Token<Arg>.fetch receiver added"])
        let single = try analyzeMembers([("src/lib.rs", .rust, "", """
        \(root)
            mod imp {
                use crate::A as Arg;
                impl crate::Fetch for super::Token<Arg> { fn fetch(self) {} }
            }
        }
        \(caller)
        """)])
        XCTAssertEqual(callEdges(in: single, from: ["run"]), ["run -> other.Token<Arg>.fetch receiver added"])
    }

    /// The library `pkg`, whose modules `a` and `b` each include `shared.rs`, which implements `super::Trait` for
    /// `super::other::Token`: in `a` the library's `Fetch` for its `Token` in `types`, which has an inherent `fetch`
    /// that borrows, and in `b` its own `Trait` for its own `Token`.
    private static let library: [MemberSource] = [
        ("pkg/src/lib.rs", .rust, "", """
        mod a;
        mod b;
        pub trait Fetch { fn fetch(self); }
        pub mod types {
            pub struct Token;
            impl Token { pub fn fetch(&self) {} }
        }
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

    /// A library whose modules `a` and `b` each include `shared.rs`, which implements `super::Trait` for
    /// `super::other::Token<argument>`: in `a` the library's `Fetch` for its generic `Token`, which
    /// has an inherent `fetch` that borrows for `Token<inherent>`, and in `b` its own `Trait` for its own `Token`.
    /// The root imports the library's `A` and `B` and ends with `lines`.
    private static func sharedImpl(for argument: String, inherent: String, lines: String) -> [MemberSource] {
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
                impl Token<\(inherent)> { pub fn fetch(&self) {} }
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
            pub trait Trait { fn fetch(self); }
            #[path = "shared.rs"]
            mod implementation;
            """),
            (
                "src/shared.rs",
                .rust,
                "",
                "impl super::Trait for super::other::Token<\(argument)> { fn fetch(self) {} }\n"
            )
        ]
    }
}
