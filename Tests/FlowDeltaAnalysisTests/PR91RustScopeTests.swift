@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust dot-call scope after PR #91: a module's implicit prelude comes only from the declarations that compile it.
final class PR91RustScopeTests: XCTestCase {
    /// A binary that re-exports its library's `other::Token` implements its own trait for the dependency's
    /// `::other::Token`, a different type that only shares the spelling of its path. The binary's impl does not reach
    /// the library's type, so the call keeps the library's inherent `fetch`, as Cargo does.
    func testABinaryImplForADependencyTypeDoesNotReachALibraryTypeOfTheSamePath() throws {
        let impls = [
            ("pub mod other { pub use pkg::other::Token; }", "::other::Token"),
            ("pub use pkg::other;\nuse ::other::Token as Foreign;", "Foreign"),
            ("pub use pkg::other;", "::other::Token")
        ]
        for (lines, owner) in impls {
            let edges = try binaryImplEdges(lines, owner: owner)
            XCTAssertEqual(edges, ["run -> other.Token.fetch receiver added"], "\(lines) \(owner)")
        }
    }

    /// The binary's impl for the library's type itself, through a path that names it where the impl is declared,
    /// does reach it, and its by-value `fetch` comes before the inherent one that borrows.
    func testABinaryImplForItsLibrarysTypeReachesIt() throws {
        let impls = [
            ("pub mod other { pub use pkg::other::Token; }", "other::Token"),
            ("pub mod other { pub use pkg::other::Token; }", "crate::other::Token"),
            ("pub use pkg::other;", "crate::other::Token")
        ]
        for (lines, owner) in impls {
            let edges = try binaryImplEdges(lines, owner: owner)
            XCTAssertEqual(edges, ["run -> <Token as Fetch>.fetch receiver added"], "\(lines) \(owner)")
        }
    }

    /// A configuration predicate may disable a module declaration that `#[no_implicit_prelude]` marks, while an
    /// alternate declaration of the same module is the one that compiles. FlowDelta does not evaluate the predicate,
    /// so the gated marker says nothing and the module keeps the implicit prelude, with its `Clone`.
    func testAGatedModuleDeclarationKeepsTheImplicitPreludeOfItsAlternate() throws {
        let gated = [
            "#[cfg(any())]\n#[no_implicit_prelude]\nmod shared {}",
            "#[no_implicit_prelude]\n#[cfg(any())]\nmod shared {}",
            "#[cfg_attr(test, cfg(any()))]\n#[no_implicit_prelude]\nmod shared {}",
            "mod shared {\n    #![no_implicit_prelude]\n    #![cfg(any())]\n}",
            "#[cfg(any())]\nmod shared {\n    #![no_implicit_prelude]\n}"
        ]
        for declaration in gated {
            let report = try analyzeMembers([("src/lib.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            \(declaration)
            #[cfg(not(any()))]
            mod shared {
                use crate::Token;
                pub fn copy(t: Token) -> Token { t.clone() }
            }
            """)])
            XCTAssertEqual(
                callEdges(in: report, from: ["shared.copy"]),
                ["shared.copy -> <Token as Clone>.clone receiver added"],
                declaration
            )
        }
    }

    /// A glob of a standard module that is neither a prelude nor the module declaring the trait exports no prelude
    /// trait. Without the implicit prelude, `core::fmt::*` so leaves the glob of another crate as the only source of
    /// `Clone`, and the call reaches that crate's trait.
    func testAStandardGlobOfAnotherModuleBringsInNoPreludeTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Token;
        impl core::clone::Clone for Token { fn clone(&self) -> Self { Token } }
        #[no_implicit_prelude]
        pub mod bare {
            use ::core::fmt::*;
            use ::ext::*;
            use crate::Token;
            impl Clone for Token { fn clone(&self) -> Token { Token } }
            fn copy(t: Token) -> Token { t.clone() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["bare.copy"]), [
            "bare.copy -> bare.<Token as Clone>.clone receiver added"
        ])
    }

    /// The 2018 prelude has no `TryInto`, and `std::fmt::*` exports none, so the glob of another crate is the only
    /// source of the `TryInto` that the module implements and calls.
    func testAStandardGlobOfAnotherModuleBringsInNoTraitThatTheEditionLacks() throws {
        let report = try analyzeRust(["pkg/src/lib.rs": """
        use std::fmt::*;
        use ext::*;
        pub struct Token;
        impl core::convert::TryInto<u8> for Token { type Error = (); fn try_into(self) -> Result<u8, ()> { Ok(1) } }
        impl TryInto for Token { fn try_into(self) -> Result<u8, ()> { Ok(1) } }
        fn convert(t: Token) -> Result<u8, ()> { t.try_into() }
        """], editions: ["pkg/src": 2018])
        XCTAssertEqual(callEdges(in: report, from: ["convert"]), [
            "convert -> <Token as TryInto>.try_into receiver added"
        ])
    }

    /// A glob of a standard prelude module brings in the traits that the module exports, and a glob of the module
    /// that declares a prelude trait brings that trait in. `v1`, like the 2015 and 2018 preludes, has no `TryInto`,
    /// so there the glob of another crate is the only source of the name.
    func testAStandardGlobBringsInTheTraitsItsModuleExports() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Token;
        impl core::clone::Clone for Token { fn clone(&self) -> Self { Token } }
        impl core::convert::TryInto<u8> for Token { type Error = (); fn try_into(self) -> Result<u8, ()> { Ok(1) } }
        #[no_implicit_prelude]
        pub mod declaring {
            use ::core::clone::*;
            use crate::Token;
            fn copy_declaring(t: Token) -> Token { t.clone() }
        }
        #[no_implicit_prelude]
        pub mod old {
            use ::std::prelude::rust_2015::*;
            use crate::Token;
            fn copy_old(t: Token) -> Token { t.clone() }
        }
        #[no_implicit_prelude]
        pub mod modern {
            use ::core::prelude::rust_2021::*;
            use crate::Token;
            fn convert_modern(t: Token) -> ::core::result::Result<u8, ()> { t.try_into() }
        }
        #[no_implicit_prelude]
        pub mod first {
            use ::core::prelude::v1::*;
            use ::ext::*;
            use crate::Token;
            impl TryInto for Token { fn try_into(self) -> Result<u8, ()> { Ok(1) } }
            fn convert_first(t: Token) -> Result<u8, ()> { t.try_into() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "declaring.copy_declaring", "old.copy_old", "modern.convert_modern", "first.convert_first"
        ]), [
            "declaring.copy_declaring -> <Token as core::clone::Clone>.clone receiver added",
            "first.convert_first -> first.<Token as TryInto>.try_into receiver added",
            "modern.convert_modern -> <Token as core::convert::TryInto<u8>>.try_into receiver added",
            "old.copy_old -> <Token as core::clone::Clone>.clone receiver added"
        ])
    }

    /// A library-only call ranks a candidate by the trait that the library's crate implements. A binary that also
    /// compiles the impl's file, and names its own `Clone` there, does not make the library's prelude `Clone` an
    /// imported trait, so a by-value `dep::Dup::clone` that the library's dependency prelude may bring in still wins.
    func testABinaryCompilingTheImplDoesNotChangeHowALibraryCallRanksIt() throws {
        for traits in ["pub trait Clone { fn clone(&self) -> Self; }", ""] {
            let report = try analyzeMembers([
                ("pkg/src/lib.rs", .rust, "", "pub mod shared;\npub mod traits {}\nmod a;\n"),
                ("pkg/src/main.rs", .rust, "", "mod shared;\nmod traits { \(traits) }\nfn main() {}\n"),
                ("pkg/src/shared.rs", .rust, "", """
                use crate::traits::*;
                pub struct Token;
                impl Clone for Token { fn clone(&self) -> Self { Token } }
                impl dep::Dup for Token { fn clone(self) -> Token { Token } }
                """),
                ("pkg/src/a.rs", .rust, "", """
                use dep::prelude::*;
                use crate::shared::Token;
                fn copy(t: Token) -> Token { t.clone() }
                """)
            ])
            XCTAssertEqual(
                callEdges(in: report, from: ["copy"]),
                ["copy -> <Token as dep::Dup>.clone receiver added"],
                traits
            )
        }
    }

    /// A prelude trait that a use, a rename or a glob of a module exporting it names at the call is exactly visible,
    /// not in scope only through the implicit prelude, so it keeps the call from a by-value `dep::Dup::clone` that a
    /// dependency prelude might re-export, as Cargo does when that prelude exports no `Dup`.
    func testAnExplicitlyImportedPreludeTraitBeatsASpeculativeReexport() throws {
        let imports = [
            "use std::clone::Clone;", "use core::clone::Clone as Duplicate;", "use std::clone::Clone as _;",
            "use std::clone::*;", "use std::prelude::rust_2021::*;", "use crate::reexports::*;"
        ]
        for line in imports {
            let edges = try byValueCloneEdges(importing: line)
            XCTAssertEqual(edges, ["copy -> <Token as Clone>.clone receiver added"], line)
        }
    }

    /// Without such a use or glob, `Clone` is in scope only through the implicit prelude, and the by-value candidate
    /// that the earlier probe step reaches still wins, whatever other standard module a glob reads.
    func testAPreludeTraitThatNoImportNamesStillCompetesInReceiverOrder() throws {
        for line in ["", "use std::fmt::*;", "use crate::reexports::Other;"] {
            let edges = try byValueCloneEdges(importing: line)
            XCTAssertEqual(edges, ["copy -> <Token as dep::Dup>.clone receiver added"], line)
        }
    }

    /// A file records no `#[no_implicit_prelude]` marker of a module that a configuration predicate gates, on its
    /// declaration or inside its body, nor of any module inside it. Ungated markers beside them still count.
    func testAFileRecordsNoPreludeMarkerOfAGatedModule() throws {
        let declarations = try XCTUnwrap(RustModules.moduleDeclarations(in: """
        #[cfg(any())]
        #[no_implicit_prelude]
        mod gated;
        #[no_implicit_prelude]
        #[cfg(feature = "x")]
        mod gated_after;
        mod inner_gated {
            #![cfg(any())]
            #![no_implicit_prelude]
        }
        #[cfg(any())]
        mod outer {
            #![no_implicit_prelude]
            #[no_implicit_prelude]
            mod nested {}
        }
        #[no_implicit_prelude]
        mod kept;
        mod open {
            #![no_implicit_prelude]
        }
        """))
        XCTAssertEqual(declarations.prelude, .init(noImplicitPrelude: [["kept"], ["open"]]))
    }

    /// The edges from a binary's call of `fetch` on its library's `other::Token`, which has an inherent `fetch` that
    /// borrows, where the binary, after the lines that name the library's type, implements its own by-value `Fetch`
    /// for the owner.
    private func binaryImplEdges(_ lines: String, owner: String) throws -> [String] {
        let report = try analyzeMembers([
            ("pkg/src/lib.rs", .rust, "", """
            pub mod other {
                pub struct Token;
                impl Token { pub fn fetch(&self) {} }
            }
            """),
            ("pkg/src/main.rs", .rust, "", """
            \(lines)
            trait Fetch { fn fetch(self); }
            impl Fetch for \(owner) { fn fetch(self) {} }
            fn run(x: other::Token) { x.fetch() }
            fn main() {}
            """)
        ])
        return callEdges(in: report, from: ["run"])
    }

    /// The edges of a call to `clone` on an owned `Token`, which implements both `Clone` and a by-value `dep::Dup`,
    /// from a module that globs `dep::prelude` and has the extra line.
    private func byValueCloneEdges(importing line: String) throws -> [String] {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            mod a;
            mod b;
            pub mod reexports { pub use std::clone::Clone; pub trait Other {} }
            """),
            ("src/a.rs", .rust, "", """
            use dep::prelude::*;
            \(line)
            use crate::b::Token;
            fn copy(t: Token) -> Token { t.clone() }
            """),
            ("src/b.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            impl dep::Dup for Token { fn clone(self) -> Token { Token } }
            """)
        ])
        return callEdges(in: report, from: ["copy"])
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
