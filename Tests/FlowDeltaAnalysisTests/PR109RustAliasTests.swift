@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #109: what an alias's parameters stand for wherever its target names them, and what an
/// alias of a type that the analysis cannot name says about the impls written for it.
final class PR109RustAliasTests: XCTestCase {
    private static let inherent = "call -> types.Token<u16>.fetch receiver added"

    /// `other::Token<T>` is `Identity<pkg::types::Token<T>>`, and `Identity<T>` is `T`, so the impl for
    /// `other::Token<u8>` is `Token<u8>`'s, none of `Token<u16>`'s, and `call` reaches the inherent `fetch` of
    /// `Token<u16>`, as Cargo builds it (`call: inherent`), while the impl for `other::Token<u16>` is the receiver
    /// type's, whose by-value `fetch` comes first, as Cargo builds it (`call: trait`). So the argument that fills an
    /// alias's parameter fills it inside each type the alias forwards to another alias, and not only where the whole
    /// argument is the parameter.
    func testAnAliasFillsItsParameterInsideTheTypesItForwards() throws {
        let other = "pub type Identity<T> = T; pub type Token<T> = Identity<pkg::types::Token<T>>;"
        for (implementing, expected) in [
            ("super::other::Token<u8>", Self.inherent),
            ("super::other::Token<u16>", "call -> <Token<u16> as super::Trait>.fetch receiver added")
        ] {
            let report = try analyzeMembers(Self.binary(other: other, implementing: implementing))
            XCTAssertEqual(callEdges(in: report, from: ["call"]), [expected], implementing)
        }
    }

    /// `other::Pair<T, U = T>` is `Pair<T, U>`, directly or through `Inner`, so the impl for `other::Pair<u8>` is
    /// `Pair<u8, u8>`'s, none of `Pair<u8, u16>`'s, and `call` reaches the inherent `fetch` of `Pair<u8, u16>`, as
    /// Cargo builds it (`call: inherent`), while the impl for `other::Pair<u8, u16>` is the receiver type's, whose
    /// by-value `fetch` comes first, as Cargo builds it (`call: trait`). So a default that names an earlier parameter
    /// takes the argument that fills that parameter.
    func testADefaultThatNamesAnEarlierParameterTakesItsArgument() throws {
        let receiver = "pkg::types::Pair<u8, u16>"
        let inherent = "call -> types.Pair<u8,u16>.fetch receiver added"
        for other in [
            "pub type Pair<T, U = T> = pkg::types::Pair<T, U>;",
            "pub type Inner<A, B> = pkg::types::Pair<A, B>; pub type Pair<T, U = T> = Inner<T, U>;"
        ] {
            for (implementing, expected) in [
                ("super::other::Pair<u8>", inherent),
                ("super::other::Pair<u8, u16>", "call -> <Pair<u8,u16> as super::Trait>.fetch receiver added")
            ] {
                let sources = Self.binary(other: other, implementing: implementing, receiver: receiver)
                let report = try analyzeMembers(sources)
                XCTAssertEqual(callEdges(in: report, from: ["call"]), [expected], "\(other) \(implementing)")
            }
        }
    }

    /// `other::Token<r#type>` is its raw parameter `r#type`, or `pkg::types::Token<r#type>`, so the impl for
    /// `other::Token<super::types::Token<u8>>` or for `other::Token<u8>` is `Token<u8>`'s, none of `Token<u16>`'s,
    /// and `call` reaches the inherent `fetch` of `Token<u16>`, as Cargo builds it (`call: inherent`), while the impl
    /// that names `u16` instead is the receiver type's, whose by-value `fetch` comes first, as Cargo builds it
    /// (`call: trait`). So a raw parameter is the parameter of its name wherever the alias's target names it.
    func testARawParameterIsTheArgumentThatFillsIt() throws {
        let whole = "pub type Token<r#type> = r#type;"
        let forwarded = "pub type Token<r#type> = pkg::types::Token<r#type>;"
        for (other, implementing, expected) in [
            (whole, "super::other::Token<super::types::Token<u8>>", Self.inherent),
            (
                whole,
                "super::other::Token<super::types::Token<u16>>",
                "call -> <Token<super::types::Token<u16>> as super::Trait>.fetch receiver added"
            ),
            (forwarded, "super::other::Token<u8>", Self.inherent),
            (forwarded, "super::other::Token<u16>", "call -> <Token<u16> as super::Trait>.fetch receiver added")
        ] {
            let report = try analyzeMembers(Self.binary(other: other, implementing: implementing))
            XCTAssertEqual(callEdges(in: report, from: ["call"]), [expected], "\(other) \(implementing)")
        }
    }

    /// `other::Token<T>` is a projection, `<T as Proj>::Item` or `T::Item`, and `u32`'s `Item` is `Token<u8>`, so
    /// the impl for `other::Token<u32>` is none of `Token<u16>`'s, and `call` reaches the inherent `fetch` of
    /// `Token<u16>`, as Cargo builds it (`call: inherent`). With `Item = Token<u16>` the impl is the receiver type's,
    /// and its by-value `fetch` comes first, as Cargo builds it (`call: trait`). Which type a projection names is
    /// unknown here, so the impl decides nothing: where the call goes elsewhere without the impl than with it, as in
    /// each of these, it has no target.
    func testAnImplForAProjectionAliasDecidesNoCall() throws {
        for alias in Self.projections {
            for item in ["u8", "u16"] {
                let sources = Self.binary(
                    other: Self.projecting(item) + alias,
                    implementing: "super::other::Token<u32>"
                )
                let report = try analyzeMembers(sources)
                XCTAssertEqual(callEdges(in: report, from: ["call"]), ["call -> ?fetch - added"], "\(alias) \(item)")
            }
        }
    }

    /// With `Item = Token<u16>`, `call` on a `&Token<u16>` reaches the inherent `fetch`, which takes the reference as
    /// it is, before the impl's by-value `fetch` could take the type, as Cargo builds it (`call: inherent`), so the
    /// call goes there whether or not the impl is the receiver type's. With `u32`'s `Item = Token<u8>`, `call` on a
    /// `Token<u8>`, which has no inherent `fetch`, reaches the impl for the projection alias `other::Token<u32>`, as
    /// Cargo builds it (`call: trait`), and no other candidate takes it. But nothing that the analysis reads says that
    /// the impl is `Token<u8>`'s, and where it is another type's, a `Deref` that the analysis does not read may take
    /// such a call to a method outside it, as in
    /// `PR110RustAlternateTests.testAnImplForAProjectionAliasTakesNoCallThatNoOtherCandidateTakes`, so this call has
    /// no target either.
    func testAnImplForAProjectionAliasLeavesTheCallsItDoesNotDecide() throws {
        for alias in Self.projections {
            for (item, receiver, expected) in [
                ("u8", "pkg::types::Token<u8>", "call -> ?fetch - added"),
                ("u16", "&pkg::types::Token<u16>", Self.inherent)
            ] {
                let other = Self.projecting(item) + alias
                let sources = Self.binary(other: other, implementing: "super::other::Token<u32>", receiver: receiver)
                let report = try analyzeMembers(sources)
                XCTAssertEqual(callEdges(in: report, from: ["call"]), [expected], "\(alias) \(receiver)")
            }
        }
    }

    /// Aliases of a projection: qualified, and through a bounded parameter.
    private static let projections = ["pub type Token<T> = <T as Proj>::Item;", "pub type Token<T: Proj> = T::Item;"]

    /// A trait `Proj` whose `Item` for `u32` is the library's `Token<item>`.
    private static func projecting(_ item: String) -> String {
        "pub trait Proj { type Item; } impl Proj for u32 { type Item = pkg::types::Token<\(item)>; } "
    }

    /// The library `pkg`, whose generic `Token` has an inherent `fetch` that borrows for `Token<u16>`, and whose
    /// `Pair` has one for `Pair<u8, u16>`, and whose module `a` includes `shared.rs` for a `Token` and a `Pair` and a
    /// `Trait` of its own; and its binary, whose module `other` holds `other`, which includes `shared.rs` too, and
    /// whose `call` calls `fetch` on its parameter of type `receiver`. `shared.rs` implements each crate's by-value
    /// `Trait` for `implementing`.
    private static func binary(
        other: String, implementing: String, receiver: String = "pkg::types::Token<u16>"
    ) -> [MemberSource] {
        [
            ("pkg/src/lib.rs", .rust, "", """
            mod a;
            pub mod types {
                pub struct Token<T>(pub T);
                impl Token<u16> { pub fn fetch(&self) -> &'static str { "inherent" } }
                pub struct Pair<A, B>(pub A, pub B);
                impl Pair<u8, u16> { pub fn fetch(&self) -> &'static str { "inherent" } }
            }
            """),
            ("pkg/src/a.rs", .rust, "", """
            use crate::types;
            pub mod other { pub struct Token<T = ()>(pub T); pub struct Pair<T = (), U = ()>(pub T, pub U); }
            pub struct Own;
            pub trait Trait { fn fetch(self) -> &'static str; }
            #[path = "shared.rs"]
            mod implementation;
            """),
            ("pkg/src/main.rs", .rust, "", """
            use pkg::types;
            mod other { \(other) }
            pub trait Trait { fn fetch(self) -> &'static str; }
            pub struct Own;
            #[path = "shared.rs"]
            mod imp;
            fn call(x: \(receiver)) -> &'static str { x.fetch() }
            fn main() {}
            """),
            (
                "pkg/src/shared.rs",
                .rust,
                "",
                "impl super::Trait for \(implementing) { fn fetch(self) -> &'static str { \"trait\" } }\n"
            )
        ]
    }
}
