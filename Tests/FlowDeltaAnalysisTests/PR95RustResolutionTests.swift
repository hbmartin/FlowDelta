@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #95: impls and paths read where each declaration compiles them.
final class PR95RustResolutionTests: XCTestCase, RustResolutionFixtures {
    /// A binary includes one file as two modules by `#[path]`, and there `super::other::Token` names its library's
    /// type in one module and the binary's own type in the other. The first inclusion implements the binary's
    /// by-value `Fetch` for the library's type, so the call on that type reaches the shared impl before the
    /// inherent `fetch` that borrows, as Cargo does, whatever the other inclusion implements the trait for.
    func testOneInclusionOfASharedFileReachesTheLibraryTypeItNames() throws {
        let report = try analyzeMembers([
            ("pkg/src/lib.rs", .rust, "", """
            pub mod other {
                pub struct Token;
                impl Token { pub fn fetch(&self) {} }
            }
            """),
            ("pkg/src/main.rs", .rust, "", """
            mod a;
            mod b;
            pub trait Fetch { fn fetch(self); }
            fn run(x: pkg::other::Token) { x.fetch() }
            fn main() {}
            """),
            ("pkg/src/a.rs", .rust, "", """
            pub mod other { pub use pkg::other::Token; }
            #[path = "shared.rs"]
            mod imp;
            """),
            ("pkg/src/b.rs", .rust, "", """
            pub mod other { pub struct Token; }
            #[path = "shared.rs"]
            mod imp;
            """),
            ("pkg/src/shared.rs", .rust, "", """
            impl crate::Fetch for super::other::Token { fn fetch(self) {} }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> <Token as crate::Fetch>.fetch receiver added"])
    }

    /// In Rust 2015 a path that starts with `::` is relative to the crate root, so a 2015 binary's
    /// `impl Fetch for ::other::Token` names its root's `other`, which re-exports its library's `Token`, and not the
    /// library `other` that the binary depends on. The binary's by-value `fetch` comes before the inherent one that
    /// borrows, as Cargo runs it.
    func testA2015AbsolutePathStartsAtTheCrateRoot() throws {
        for lines in ["pub mod other { pub use pkg::other::Token; }", "pub use pkg::other;"] {
            let edges = try binaryImplEdges(lines, edition: 2015)
            XCTAssertEqual(edges, ["run -> <Token as Fetch>.fetch receiver added"], lines)
        }
    }

    /// From Rust 2018 on, `::other` names the external crate `other`, whose `Token` is another type, so the binary's
    /// impl does not reach its library's type and the call keeps the library's inherent `fetch`.
    func testA2018AbsolutePathNamesTheExternalCrate() throws {
        for edition in [2018, 2021] {
            for lines in ["pub mod other { pub use pkg::other::Token; }", "pub use pkg::other;"] {
                let edges = try binaryImplEdges(lines, edition: edition)
                XCTAssertEqual(edges, ["run -> other.Token.fetch receiver added"], "\(edition) \(lines)")
            }
        }
    }

    /// A 2015 crate's `use ::other::helper` and `use ::other::*` name the root's module `other`, so the bare calls
    /// reach its `helper`. From 2018 on they name the external crate `other`, which has no analyzed `helper`.
    func testA2015AbsoluteImportOfAFunctionStartsAtTheCrateRoot() throws {
        let expected = [
            2015: ["a.named -> other.helper direct added", "b.globbed -> other.helper direct added"],
            2018: ["a.named -> ?helper - added", "b.globbed -> ?helper - added"]
        ]
        for (edition, edges) in expected {
            let report = try analyzeRust(["pkg/src/lib.rs": """
            pub mod other { pub fn helper() {} }
            mod a {
                use ::other::helper;
                fn named() { helper() }
            }
            mod b {
                use ::other::*;
                fn globbed() { helper() }
            }
            """], editions: ["pkg/src": edition])
            XCTAssertEqual(callEdges(in: report, from: ["a.named", "b.globbed"]), edges, "\(edition)")
        }
    }

    /// A 2015 crate's `use ::dep::prelude::*` reads its root's module `dep`, which exports no trait, and not the
    /// prelude of the dependency `dep`, which might re-export `dep::Dup`. `Clone` is then the only trait in scope
    /// with a `clone`, so the call reaches it, while from 2018 on the dependency's by-value `Dup::clone` still wins.
    func testA2015AbsoluteGlobOfARootModuleIsNoDependencyPrelude() throws {
        let expected = [
            2015: ["copy -> <Token as Clone>.clone receiver added"],
            2018: ["copy -> <Token as dep::Dup>.clone receiver added"]
        ]
        for (edition, edges) in expected {
            let report = try analyzeRust([
                "pkg/src/lib.rs": "mod a;\nmod b;\npub mod dep { pub mod prelude {} }\n",
                "pkg/src/a.rs": """
                use ::dep::prelude::*;
                use crate::b::Token;
                fn copy(t: Token) -> Token { t.clone() }
                """,
                "pkg/src/b.rs": """
                pub struct Token;
                impl Clone for Token { fn clone(&self) -> Self { Token } }
                impl dep::Dup for Token { fn clone(self) -> Token { Token } }
                """
            ], editions: ["pkg/src": edition])
            XCTAssertEqual(callEdges(in: report, from: ["copy"]), edges, "\(edition)")
        }
    }

    /// A module that a configuration predicate gates, and that `#[no_implicit_prelude]` marks wherever it is
    /// declared, has no implicit prelude whenever it compiles. Its local `Dup` is then the only trait in scope with a
    /// `clone`, so the call reaches `Dup::clone`, as Cargo runs it, however the gate and the marker are written.
    func testALoneGatedModuleKeepsItsPreludeMarker() throws {
        let body = """
        use crate::Token;
        trait Dup { fn clone(&self) -> Token; }
        impl Dup for Token { fn clone(&self) -> Token { Token } }
        fn copy(x: Token) -> Token { x.clone() }
        """
        let inline = [
            "#[cfg(unix)]\n#[no_implicit_prelude]\nmod m {\n\(body)\n}",
            "#[no_implicit_prelude]\n#[cfg(unix)]\nmod m {\n\(body)\n}",
            "#[cfg_attr(test, cfg(unix))]\n#[no_implicit_prelude]\nmod m {\n\(body)\n}",
            "mod m {\n#![cfg(unix)]\n#![no_implicit_prelude]\n\(body)\n}",
            "#[cfg(unix)]\nmod m {\n#![no_implicit_prelude]\n\(body)\n}"
        ]
        for declaration in inline {
            let edges = try cloneEdges(["src/lib.rs": declaration], from: "m.copy")
            XCTAssertEqual(edges, ["m.copy -> m.<Token as Dup>.clone receiver added"], declaration)
        }
        let files = [
            ("#[cfg(unix)]\n#[no_implicit_prelude]\nmod m;", body),
            ("#[cfg(unix)]\nmod m;", "#![no_implicit_prelude]\n\(body)"),
            ("mod m;", "#![cfg(unix)]\n#![no_implicit_prelude]\n\(body)")
        ]
        for (declaration, file) in files {
            let edges = try cloneEdges(["src/lib.rs": declaration, "src/m.rs": file], from: "copy")
            XCTAssertEqual(edges, ["copy -> <Token as Dup>.clone receiver added"], "\(declaration) \(file)")
        }
    }

    /// A gated module's body is still read for the modules inside it, and a module that every declaration marks
    /// has no implicit prelude even where its declarations are alternates.
    func testMarkersInsideGatedModulesAndOnEveryAlternateCount() throws {
        let body = """
        use crate::Token;
        trait Dup { fn clone(&self) -> Token; }
        impl Dup for Token { fn clone(&self) -> Token { Token } }
        fn copy(x: Token) -> Token { x.clone() }
        """
        let nested = "#[cfg(unix)]\nmod outer {\n#[no_implicit_prelude]\nmod m {\n\(body)\n}\n}"
        XCTAssertEqual(
            try cloneEdges(["src/lib.rs": nested], from: "outer.m.copy"),
            ["outer.m.copy -> outer.m.<Token as Dup>.clone receiver added"]
        )
        let inherited = "#[cfg(unix)]\n#[no_implicit_prelude]\nmod outer {\nmod m {\n\(body)\n}\n}\n"
            + "#[cfg(not(unix))]\nmod outer {}"
        XCTAssertEqual(
            try cloneEdges(["src/lib.rs": inherited], from: "outer.m.copy"),
            ["outer.m.copy -> outer.m.<Token as Dup>.clone receiver added"]
        )
        let alternates = [
            ["src/lib.rs": "#[cfg(unix)]\n#[no_implicit_prelude]\nmod m {\n\(body)\n}\n"
                + "#[cfg(not(unix))]\n#[no_implicit_prelude]\nmod m {}"],
            [
                "src/lib.rs": "#[cfg(unix)]\nmod m {\n#![no_implicit_prelude]\n\(body)\n}\n#[cfg(not(unix))]\nmod m;",
                "src/m.rs": "#![cfg(not(unix))]\n#![no_implicit_prelude]"
            ]
        ]
        for files in alternates {
            let edges = try cloneEdges(files, from: "m.copy")
            XCTAssertEqual(edges, ["m.copy -> m.<Token as Dup>.clone receiver added"], "\(files)")
        }
    }

    /// Where alternate bodies of a module in one file disagree on the marker, which FlowDelta does not tell apart, or
    /// an unmarked body has a marked alternate without a body, code in the body keeps the implicit prelude, so
    /// `Clone::clone` and the local `Dup::clone` both apply and the call has no single target. A marked body whose
    /// alternate has no body is no longer one of these: its code has no implicit prelude
    /// (`PR98RustResolutionTests.testCodeInAnInlineBodyKeepsThatBodysPreludeMarker`).
    func testAlternatesThatDisagreeOnTheMarkerKeepThePrelude() throws {
        let body = """
        use crate::Token;
        trait Dup { fn clone(&self) -> Token; }
        impl Dup for Token { fn clone(&self) -> Token { Token } }
        fn copy(x: Token) -> Token { x.clone() }
        """
        let alternates = [
            ["src/lib.rs": "#[cfg(unix)]\n#[no_implicit_prelude]\nmod m {\n\(body)\n}\n#[cfg(not(unix))]\nmod m {}"],
            [
                "src/lib.rs": "#[cfg(unix)]\nmod m {\n\(body)\n}\n#[cfg(not(unix))]\n#[no_implicit_prelude]\nmod m;",
                "src/m.rs": "#![cfg(not(unix))]"
            ]
        ]
        for files in alternates {
            let edges = try cloneEdges(files, from: "m.copy")
            XCTAssertEqual(edges, ["m.copy -> ?clone - added"], "\(files)")
        }
    }

    /// A file records whether each `mod` item is marked, whatever configuration predicate gates it, on the item or
    /// inside its body, and a module inside a marked one is marked too. It records the unmarked items by whether they
    /// have a body, which an alternate's marker cannot outweigh.
    func testAFileRecordsThePreludeMarkerOfEachModuleDeclaration() throws {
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
            mod nested {}
        }
        mod plain;
        #[cfg(not(any()))]
        mod alternate {
            mod deep {}
        }
        """))
        XCTAssertEqual(declarations.prelude, .init(
            noImplicitPrelude: [["gated"], ["gated_after"], ["inner_gated"], ["outer"], ["outer", "nested"]],
            unmarkedInline: [["alternate"], ["alternate", "deep"]],
            unmarkedExternal: [["plain"]]
        ))
    }
}

/// The fixtures that the Rust resolution tests from PR #95 on share.
protocol RustResolutionFixtures: XCTestCase {}

extension RustResolutionFixtures {
    /// The edges from the caller in a library whose root, before the files' text, declares a `Token` that
    /// implements `Clone`.
    func cloneEdges(_ files: [String: String], from caller: String) throws -> [String] {
        var sources = files
        sources["src/lib.rs"] = """
        pub struct Token;
        impl Clone for Token { fn clone(&self) -> Self { Token } }
        \(files["src/lib.rs"] ?? "")
        """
        let report = try analyzeMembers(sources.sorted { $0.key < $1.key }.map { ($0.key, .rust, "", $0.value) })
        return callEdges(in: report, from: [caller])
    }

    /// The edges from a binary's call of `fetch` on its library's `other::Token`, which has an inherent `fetch` that
    /// borrows, where the binary of the edition, after the lines that name the library's type, implements its own
    /// by-value `Fetch` for `::other::Token`. The library `other` that the package depends on has a `Token` too.
    func binaryImplEdges(_ lines: String, edition: Int) throws -> [String] {
        let report = try analyzeRust([
            "other/src/lib.rs": "pub struct Token;\nimpl Token { pub fn fetch(&self) {} }\n",
            "pkg/src/lib.rs": """
            pub mod other {
                pub struct Token;
                impl Token { pub fn fetch(&self) {} }
            }
            """,
            "pkg/src/main.rs": """
            extern crate pkg;
            \(lines)
            trait Fetch { fn fetch(self); }
            impl Fetch for ::other::Token { fn fetch(self) {} }
            fn run(x: other::Token) { x.fetch() }
            fn main() {}
            """
        ], editions: ["pkg/src": edition])
        return callEdges(in: report, from: ["run"])
    }

    /// The analyzed report of Rust files that are new in the target, read with the Cargo editions of their
    /// packages' source directories.
    func analyzeRust(_ sources: [String: String], editions: [String: Int]) throws -> RevisionFlowDeltaReport {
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
