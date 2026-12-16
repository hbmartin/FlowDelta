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

    /// `#[no_implicit_prelude]` leaves std's `Clone` out of a module and its descendants, so the imported `Clone` of
    /// another crate is the only one in method scope there. Outside them, the prelude's `Clone` competes with it.
    func testAModuleWithoutTheImplicitPreludeCallsOnlyItsImportedTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Token;
        impl Clone for Token { fn clone(&self) -> Self { Token } }
        impl ext::Clone for Token { fn clone(&self) -> Self { Token } }
        #[no_implicit_prelude]
        pub mod bare {
            use ::ext::Clone;
            use crate::Token;
            fn copy(t: Token) -> Token { t.clone() }
            pub mod inner {
                use ::ext::Clone;
                use crate::Token;
                fn copy_inner(t: Token) -> Token { t.clone() }
            }
        }
        pub mod full {
            use ext::Clone;
            use crate::Token;
            fn copy_full(t: Token) -> Token { t.clone() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["bare.copy", "bare.inner.copy_inner", "full.copy_full"]), [
            "bare.copy -> <Token as ext::Clone>.clone receiver added",
            "bare.inner.copy_inner -> <Token as ext::Clone>.clone receiver added",
            "full.copy_full -> ?clone - added"
        ])
    }

    /// A module file whose own inner attribute or whose declaration drops the implicit prelude has none either.
    func testAModuleFileWithoutTheImplicitPreludeCallsOnlyItsImportedTrait() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            impl ext::Clone for Token { fn clone(&self) -> Self { Token } }
            mod inner_attribute;
            #[no_implicit_prelude]
            mod outer_attribute;
            """),
            ("src/inner_attribute.rs", .rust, "", """
            #![no_implicit_prelude]
            use ::ext::Clone;
            use crate::Token;
            fn copy_inner(t: Token) -> Token { t.clone() }
            """),
            ("src/outer_attribute.rs", .rust, "", """
            use ::ext::Clone;
            use crate::Token;
            fn copy_outer(t: Token) -> Token { t.clone() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["copy_inner", "copy_outer"]), [
            "copy_inner -> <Token as ext::Clone>.clone receiver added",
            "copy_outer -> <Token as ext::Clone>.clone receiver added"
        ])
    }

    /// A module without the implicit prelude can still bring std's trait in, by importing it or a prelude by a glob.
    func testAModuleWithoutTheImplicitPreludeCanImportTheStandardTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Token;
        impl Clone for Token { fn clone(&self) -> Self { Token } }
        #[no_implicit_prelude]
        pub mod named {
            use ::core::clone::Clone;
            use crate::Token;
            fn copy_named(t: Token) -> Token { t.clone() }
        }
        #[no_implicit_prelude]
        pub mod globbed {
            use ::std::prelude::rust_2021::*;
            use crate::Token;
            fn copy_globbed(t: Token) -> Token { t.clone() }
        }
        #[no_implicit_prelude]
        pub mod missing {
            use crate::Token;
            fn copy_missing(t: Token) -> Token { t.clone() }
        }
        """)])
        XCTAssertEqual(
            callEdges(in: report, from: ["named.copy_named", "globbed.copy_globbed", "missing.copy_missing"]),
            [
                "globbed.copy_globbed -> <Token as Clone>.clone receiver added",
                "missing.copy_missing -> ?clone - added",
                "named.copy_named -> <Token as Clone>.clone receiver added"
            ]
        )
    }

    /// A `#![no_std]` crate's prelude is core's, which has no `ToOwned`, so only the imported `ToOwned` of another
    /// crate is in method scope in any of the crate's modules.
    func testANoStdCrateCallsOnlyTheImportedTraitThatCoresPreludeLacks() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            #![no_std]
            extern crate alloc;
            pub struct Token;
            impl alloc::borrow::ToOwned for Token { type Owned = Token; fn to_owned(&self) -> Token { Token } }
            impl ext::ToOwned for Token { fn to_owned(&self) -> Token { Token } }
            mod user;
            """),
            ("src/user.rs", .rust, "", """
            use ext::ToOwned;
            use crate::Token;
            fn copy(t: Token) -> Token { t.to_owned() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["copy"]), [
            "copy -> <Token as ext::ToOwned>.to_owned receiver added"
        ])
    }

    /// Core's prelude still has `Clone`, so a `#![no_std]` crate keeps it in method scope beside an imported one.
    func testANoStdCrateKeepsCoresPreludeTraitsInScope() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        #![no_std]
        use ext::Clone;
        pub struct Token;
        impl core::clone::Clone for Token { fn clone(&self) -> Self { Token } }
        impl ext::Clone for Token { fn clone(&self) -> Self { Token } }
        fn copy(t: Token) -> Token { t.clone() }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["copy"]), ["copy -> ?clone - added"])
    }

    /// The 2015 and 2018 preludes have no `TryInto`, so a crate of those editions calls the imported `TryInto` of
    /// another crate. From 2021 on, the prelude's `TryInto` stays in method scope beside it, as an unknown edition
    /// is taken to be.
    func testTheEditionDecidesWhetherThePreludeHasTryInto() throws {
        let source = """
        use ext::TryInto;
        pub struct Token;
        impl core::convert::TryInto<u8> for Token { type Error = (); fn try_into(self) -> Result<u8, ()> { Ok(1) } }
        impl ext::TryInto for Token { fn try_into(self) -> Result<u8, ()> { Ok(1) } }
        fn convert(t: Token) -> Result<u8, ()> { t.try_into() }
        """
        let expected: [Int?: [String]] = [
            2015: ["convert -> <Token as ext::TryInto>.try_into receiver added"],
            2018: ["convert -> <Token as ext::TryInto>.try_into receiver added"],
            2021: ["convert -> ?try_into - added"],
            2024: ["convert -> ?try_into - added"],
            nil: ["convert -> ?try_into - added"]
        ]
        for (edition, edges) in expected {
            let report = try analyzeRust(["pkg/src/lib.rs": source], editions: edition.map { ["pkg/src": $0] })
            XCTAssertEqual(callEdges(in: report, from: ["convert"]), edges, "\(edition.map(String.init) ?? "unknown")")
        }
    }

    /// A file records an unconditional `#![no_std]` at its top and the modules that `#[no_implicit_prelude]` marks,
    /// on the module or inside it. An attribute that `cfg_attr` applies, one with arguments, and one elsewhere are
    /// not read.
    func testAFileRecordsOnlyTheAttributesThatChangeThePrelude() throws {
        let marked = try XCTUnwrap(RustModules.moduleDeclarations(in: """
        #![no_std]
        #![no_implicit_prelude]
        #[no_implicit_prelude]
        // A comment between the attribute and its module.
        mod outer;
        mod inline {
            #![no_implicit_prelude]
            #[no_implicit_prelude]
            pub mod nested {}
        }
        #[no_implicit_prelude]
        fn function() {}
        """))
        XCTAssertEqual(marked.prelude, .init(
            noStd: true, noImplicitPrelude: [[], ["outer"], ["inline"], ["inline", "nested"]]
        ))
        XCTAssertNil(try XCTUnwrap(RustModules.moduleDeclarations(in: """
        #![cfg_attr(not(feature = "std"), no_std)]
        #![no_std(extra)]
        mod inline { #![no_std] }
        """)).prelude)
    }

    /// `#![no_std]` counts only in a crate root, and `#[no_implicit_prelude]` also covers the modules inside the one it
    /// marks, in each crate that compiles the file.
    func testTheIndexGivesEachModuleThePreludeOfItsCrateAndModules() {
        let target = RevisionIdentity("target")
        let index = RustModules.Index(snapshots: [
            ("src/lib.rs", "#![no_std]\nmod shared;\n"),
            ("src/main.rs", "mod shared;\nfn main() {}\n"),
            ("src/shared.rs", "#![no_std]\n#[no_implicit_prelude]\nmod bare { mod deep {} }\nmod open {}\n")
        ].map { SourceSnapshot(path: $0.0, revision: target, language: .rust, text: $0.1) })
        let preludes = [
            ("src/lib.rs", ["shared"]), ("src/main.rs", ["shared"]), ("src/main.rs", ["shared", "bare", "deep"]),
            ("src/main.rs", ["shared", "open"])
        ].map { index.prelude(of: .init(crate: $0.0, path: $0.1)) }
        XCTAssertEqual(preludes.map(\.isStandard), [false, true, true, true])
        XCTAssertEqual(preludes.map(\.isImplicit), [true, true, false, true])
        XCTAssertEqual(Set(preludes.map(\.edition)), [2021])
    }

    /// The analyzed report of Rust files that are new in the target, read with the Cargo editions of their
    /// packages' source directories.
    private func analyzeRust(_ sources: [String: String], editions: [String: Int]?) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        var context = RustModules.RevisionContext()
        context.editions = editions
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: sources.sorted { $0.key < $1.key }.map { path, text in
                FileComparison(
                    old: SourceSnapshot(path: path, revision: base, language: .rust, text: "")
                        .with(rustRevisionContext: context),
                    new: SourceSnapshot(path: path, revision: target, language: .rust, text: text)
                        .with(rustRevisionContext: context)
                )
            }
        ))
    }
}
