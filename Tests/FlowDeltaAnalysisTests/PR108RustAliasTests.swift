@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #108: what an alias in an impl's self type says once it is expanded, with its target's
/// generic arguments, its own parameters and its references.
final class PR108RustAliasTests: XCTestCase {
    /// The binary of `pkg` includes `shared.rs`, which implements its own by-value `Trait` for `other::Token`, an
    /// alias of the library's `Token<u8>`, so the impl is none of `Token<u16>`'s, and `call` reaches the inherent
    /// `fetch` of `Token<u16>`, as Cargo builds it (`call: inherent`). An alias of `Token<u16>` names the receiver's
    /// type, and its by-value `fetch` comes first, as Cargo builds it (`call: trait`). So it goes where the alias's
    /// parameter, filled by the impl's argument or by its default, or by an alias that forwards its own, gives the
    /// target its argument.
    func testAnAliasKeepsItsTargetsGenericArguments() throws {
        let inherent = "call -> types.Token<u16>.fetch receiver added"
        let forwarded = "pub type Token<T> = pkg::types::Token<T>;"
        let nested = "pub type Inner<T> = pkg::types::Token<T>; pub type Token<T> = Inner<T>;"
        for (other, implementing, expected) in [
            ("pub type Token = pkg::types::Token<u8>;", "super::other::Token", inherent),
            ("pub type Token = pkg::types::Token<u16>;", "super::other::Token", "<Token as super::Trait>"),
            (forwarded, "super::other::Token<u8>", inherent),
            (forwarded, "super::other::Token<u16>", "<Token<u16> as super::Trait>"),
            ("pub type Token<T = u8> = pkg::types::Token<T>;", "super::other::Token", inherent),
            ("pub type Token<T = u16> = pkg::types::Token<T>;", "super::other::Token", "<Token as super::Trait>"),
            (nested, "super::other::Token<u8>", inherent),
            (nested, "super::other::Token<u16>", "<Token<u16> as super::Trait>")
        ] {
            let report = try analyzeMembers(Self.binary(other: other, implementing: implementing))
            let edge = expected == inherent ? inherent : "call -> \(expected).fetch receiver added"
            XCTAssertEqual(callEdges(in: report, from: ["call"]), [edge], "\(other) \(implementing)")
        }
    }

    /// `other::Token<T>` is its parameter `T`, whatever `other` imports as `T`, so the impl for `Token<super::Own>`
    /// is the binary's `Own`'s, and `call` reaches the inherent `fetch` of `Token<u16>`, as Cargo builds it
    /// (`call: inherent`), while the impl for `Token<super::types::Token<u16>>` is the receiver type's, whose by-value
    /// `fetch` comes first, as Cargo builds it (`call: trait`).
    func testAnAliasesParameterIsTheArgumentThatFillsIt() throws {
        let other = "#[allow(unused_imports)] use pkg::types::Token as T; pub type Token<T> = T;"
        for (implemented, expected) in [
            ("super::other::Token<super::Own>", "call -> types.Token<u16>.fetch receiver added"),
            (
                "super::other::Token<super::types::Token<u16>>",
                "call -> <Token<super::types::Token<u16>> as super::Trait>.fetch receiver added"
            )
        ] {
            let report = try analyzeMembers(Self.binary(other: other, implementing: implemented))
            XCTAssertEqual(callEdges(in: report, from: ["call"]), [expected], implemented)
        }
    }

    /// `other::Token` aliases a reference to the binary's `Other`, so the impl is `&Other`'s, none of the library
    /// type's, and `call` reaches the inherent `fetch` of `Token<u16>`, as Cargo builds it (`call: inherent`). So it
    /// goes for an alias of a reference to the library's `Token<u8>`.
    func testAnAliasOfAReferenceToAnotherTypeNamesNoneOfTheReceivers() throws {
        for other in [
            "pub struct Other; pub type Token = &'static Other;",
            "pub type Token = &'static pkg::types::Token<u8>;"
        ] {
            let report = try analyzeMembers(Self.binary(other: other, implementing: "super::other::Token"))
            XCTAssertEqual(
                callEdges(in: report, from: ["call"]), ["call -> types.Token<u16>.fetch receiver added"], other
            )
        }
    }

    /// The library `pkg`, whose generic `Token` has an inherent `fetch` that borrows for `Token<u16>`, and whose
    /// module `a` includes `shared.rs` for a `Token` and a `Trait` of its own; and its binary, whose module `other`
    /// holds `other`, and which includes `shared.rs` too. `shared.rs` implements each crate's by-value `Trait` for
    /// `implementing`.
    private static func binary(other: String, implementing: String) -> [MemberSource] {
        [
            ("pkg/src/lib.rs", .rust, "", """
            mod a;
            pub mod types {
                pub struct Token<T>(pub T);
                impl Token<u16> { pub fn fetch(&self) -> &'static str { "inherent" } }
            }
            """),
            ("pkg/src/a.rs", .rust, "", """
            use crate::types;
            pub mod other { pub struct Token<T = ()>(pub T); }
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
            fn call(x: pkg::types::Token<u16>) -> &'static str { x.fetch() }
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
