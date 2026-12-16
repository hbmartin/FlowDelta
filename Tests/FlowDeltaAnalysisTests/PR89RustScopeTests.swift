@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust dot-call scope after PR #89: each crate that compiles a shared file finds its own impls, a by-value candidate
/// that an earlier autoref step reaches beats an exactly visible prelude trait, and the prelude whose traits stay in
/// scope is the one the caller's crate, module and edition actually inject.
final class PR89RustScopeTests: XCTestCase {
    /// A file that a library and a binary both compile names the library's type in both crates, but each crate
    /// implements its own `Store` for it. The crates disagree, so the call has no one target, however the binary
    /// spells the type it implements.
    func testASharedFileCallsTheImplOfEachCrateThatCompilesIt() throws {
        for owner in ["Receiver", "crate::Receiver"] {
            let report = try analyzeMembers([
                ("pkg/src/lib.rs", .rust, "", """
                pub struct Receiver;
                pub trait Store { fn fetch(&self); }
                impl Store for Receiver { fn fetch(&self) {} }
                mod shared;
                """),
                ("pkg/src/main.rs", .rust, "", """
                pub use pkg::Receiver;
                pub trait Store { fn fetch(&self); }
                impl Store for \(owner) { fn fetch(&self) {} }
                mod shared;
                fn main() {}
                """),
                ("pkg/src/shared.rs", .rust, "", """
                use crate::{Receiver, Store};
                fn call(x: Receiver) { x.fetch() }
                """)
            ])
            XCTAssertEqual(callEdges(in: report, from: ["call"]), ["call -> ?fetch - added"], owner)
        }
    }

    /// When only the library implements the trait that both crates name, both crates agree on its impl.
    func testASharedFileCallsTheOneImplThatEveryCrateFinds() throws {
        let report = try analyzeMembers([
            ("pkg/src/lib.rs", .rust, "", """
            pub struct Receiver;
            pub trait Store { fn fetch(&self); }
            impl Store for Receiver { fn fetch(&self) {} }
            mod shared;
            """),
            ("pkg/src/main.rs", .rust, "", """
            pub use pkg::{Receiver, Store};
            mod shared;
            fn main() {}
            """),
            ("pkg/src/shared.rs", .rust, "", """
            use crate::{Receiver, Store};
            fn call(x: Receiver) { x.fetch() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["call"]), ["call -> <Receiver as Store>.fetch receiver added"])
    }

    /// A binary's own impl for a type of its library is a candidate there, beside the library's impls.
    func testABinaryCallsItsOwnImplForATypeOfItsLibrary() throws {
        let report = try analyzeMembers([
            ("pkg/src/lib.rs", .rust, "", """
            pub struct Receiver;
            pub trait Store { fn fetch(&self); }
            impl Store for Receiver { fn fetch(&self) {} }
            """),
            ("pkg/src/main.rs", .rust, "", """
            pub use pkg::Receiver;
            trait Fetch { fn fetch(&self); }
            impl Fetch for crate::Receiver { fn fetch(&self) {} }
            fn run(x: Receiver) { x.fetch() }
            fn main() {}
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> <Receiver as Fetch>.fetch receiver added"])
    }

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
