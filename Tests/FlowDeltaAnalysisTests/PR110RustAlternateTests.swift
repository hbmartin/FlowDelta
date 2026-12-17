@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust resolution after PR #110: files that alternate `#[path]` files of a module load only under predicates of
/// their own, methods that only some alternates supply, called from a file that compiles whichever one does, and calls
/// that no candidate takes without those methods or the impls for a type the analysis cannot name.
final class PR110RustAlternateTests: XCTestCase {
    /// Alternate declarations of `m` load `a.rs` and `b.rs`, and each loads `caller.rs` as `m::caller` under `cfg(x)`
    /// and `methods.rs` as `m::methods` under `cfg(not(x))`, or, in the second crate, loads both with no predicate
    /// while an inner `#![cfg(x)]` gates `caller.rs` and `#![cfg(not(x))]` gates `methods.rs`. `caller.rs` implements
    /// its own trait for the root's `Token` and calls `Token::f()` and `token.g()`, and `methods.rs` gives `Token` an
    /// inherent `f` and `g`. `rustc --edition 2021` builds each crate with `--cfg x` and without, and a run with
    /// `--cfg x`, the only configuration that compiles `caller.rs`, prints that both calls reach the trait's methods.
    /// Each alternate loads the two files, but only where a predicate holds, so neither file loads wherever the
    /// alternates' parent does, and the inherent methods, which may not compile with the caller, take no call.
    func testAFileThatAlternatesLoadOnlyUnderAPredicateIsNoSharedLoad() throws {
        let gatedItems = Self.module("caller", gate: "x") + Self.module("methods", gate: "not(x)")
        let ungated = Self.module("caller") + Self.module("methods")
        for (alternate, caller, methods) in [
            (gatedItems, Self.caller, Self.methods),
            (ungated, "#![cfg(x)]\n\n" + Self.caller, "#![cfg(not(x))]\n\n" + Self.methods)
        ] {
            let report = try analyzeMembers(Self.crate(
                root: Self.root,
                files: [
                    ("src/a.rs", alternate),
                    ("src/b.rs", alternate),
                    ("src/caller.rs", caller),
                    ("src/methods.rs", methods)
                ]
            ))
            XCTAssertEqual(
                Self.fileEdges(in: report, from: ["call", "dot"]),
                ["src/caller.rs call -> ?f", "src/caller.rs dot -> ?g"],
                alternate + caller
            )
        }
    }

    /// Alternate declarations of `m` load `a.rs` and `b.rs`, and each loads `caller.rs` as `m::caller`, while only
    /// `a.rs` loads `methods.rs`. `caller.rs` implements its own trait for the root's `Token` and calls `Token::f()`
    /// and `token.g()`, and `methods.rs` gives `Token` an inherent `f` and `g`. `rustc --edition 2021` builds the
    /// crate with `--cfg x` and without, and the runs print that both calls reach the inherent methods with `--cfg x`
    /// and the trait's without. `caller.rs` compiles whichever alternate does, and the inherent methods only where
    /// `a.rs` does, so the calls have no single target.
    func testAMethodOfOneAlternateDoesNotOutrankATraitMethodOfAFileEveryAlternateLoads() throws {
        let report = try analyzeMembers(Self.crate(
            root: Self.root,
            files: [
                ("src/a.rs", Self.module("caller") + Self.module("methods")),
                ("src/b.rs", Self.module("caller")),
                ("src/caller.rs", Self.caller),
                ("src/methods.rs", Self.methods)
            ]
        ))
        XCTAssertEqual(
            Self.fileEdges(in: report, from: ["call", "dot"]),
            ["src/caller.rs call -> ?f", "src/caller.rs dot -> ?g"]
        )
    }

    /// Alternate declarations of `m` load `a.rs` and `b.rs`, and each loads `caller.rs` as `m::caller` with no
    /// predicate and `methods.rs` as `m::methods` under `cfg(not(x))`. `caller.rs` implements its own trait for the
    /// root's `Token` and calls `Token::f()` and `token.g()`, and `methods.rs` gives `Token` an inherent `f` and `g`.
    /// `rustc --edition 2021` builds the crate with `--cfg x` and without, and the runs print that both calls reach
    /// the trait's methods with `--cfg x` and the inherent methods without. `caller.rs` loads wherever the alternates'
    /// parent does, and `methods.rs` only where a predicate holds, so the calls have no single target.
    func testAMethodThatAlternatesLoadOnlyUnderAPredicateDoesNotOutrankATraitMethodOfASharedFile() throws {
        let alternate = Self.module("caller") + Self.module("methods", gate: "not(x)")
        let report = try analyzeMembers(Self.crate(
            root: Self.root,
            files: [
                ("src/a.rs", alternate),
                ("src/b.rs", alternate),
                ("src/caller.rs", Self.caller),
                ("src/methods.rs", Self.methods)
            ]
        ))
        XCTAssertEqual(
            Self.fileEdges(in: report, from: ["call", "dot"]),
            ["src/caller.rs call -> ?f", "src/caller.rs dot -> ?g"]
        )
    }

    /// The crate's root declares `Token` and alternates of `m` that load `a.rs` and `b.rs`, implements its own trait
    /// for `Token` and calls `Token::f()` and `token.g()`, and only `a.rs` loads `methods.rs`, which gives `Token` an
    /// inherent `f` and `g`. `rustc --edition 2021` builds the crate with `--cfg x` and without, and the runs print
    /// that both calls reach the inherent methods with `--cfg x` and the trait's without. The root compiles in every
    /// configuration, and the inherent methods only where `a.rs` does, so the calls have no single target.
    func testAMethodOfOneAlternateDoesNotOutrankATraitMethodOfAFileOutsideTheAlternates() throws {
        let report = try analyzeMembers(Self.crate(
            root: Self.root + "\n" + Self.caller.replacingOccurrences(of: "crate::Token", with: "Token"),
            files: [
                ("src/a.rs", Self.module("methods")),
                ("src/b.rs", ""),
                ("src/methods.rs", Self.methods)
            ]
        ))
        XCTAssertEqual(
            Self.fileEdges(in: report, from: ["call", "dot"]),
            ["src/lib.rs call -> ?f", "src/lib.rs dot -> ?g"]
        )
    }

    /// The crate's root declares `Token` and alternates of `m` that load `a.rs` and `b.rs`, and calls `Token::f()`
    /// and `token.g()` under `cfg(x)`, and only `a.rs` loads `methods.rs`, which gives `Token` an inherent `f` and
    /// `g`. `rustc --edition 2021` builds the crate with `--cfg x` and without, and the run with `--cfg x`, the only
    /// configuration that compiles the calls, prints that both reach the inherent methods. No other candidate takes
    /// the calls, so the methods of the one alternate do.
    func testAMethodOfOneAlternateTakesACallThatNoOtherCandidateTakes() throws {
        let calls = """

        #[cfg(x)]
        pub fn call() -> &'static str {
            Token::f()
        }

        #[cfg(x)]
        pub fn dot(token: &Token) -> &'static str {
            token.g()
        }
        """
        let report = try analyzeMembers(Self.crate(
            root: Self.root + calls,
            files: [
                ("src/a.rs", Self.module("methods")),
                ("src/b.rs", ""),
                ("src/methods.rs", Self.methods)
            ]
        ))
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call", "dot"]), [
            "src/lib.rs call -> src/methods.rs Token.f",
            "src/lib.rs dot -> src/methods.rs Token.g"
        ])
    }

    /// The library `pkg` gives its generic `Token` a `Deref` to `str` for `Token<u16>`, and its module `a` includes
    /// `shared.rs` for a `Token` and a `Trait` of its own. Its binary's module `other` holds `Token<T>`, an alias of
    /// the projection `<T as Proj>::Item` or `T::Item`, where `u32`'s `Item` is `pkg::types::Token<u8>`, and includes
    /// `shared.rs` too, which implements each crate's `Trait`, whose `trim` borrows, for `other::Token<u32>`. The
    /// binary's `call` calls `trim` on a `&pkg::types::Token<u16>`. `cargo run` builds the binary with each alias,
    /// and prints that the call reaches `str::trim` through the `Deref`, which the analysis does not read, and that
    /// the impl is `Token<u8>`'s. Which type the projection names is unknown here, so without that impl no candidate
    /// takes the call, but the impl does not take it either: the call has no target.
    func testAnImplForAProjectionAliasTakesNoCallThatNoOtherCandidateTakes() throws {
        for alias in ["pub type Token<T> = <T as Proj>::Item;", "pub type Token<T: Proj> = T::Item;"] {
            let report = try analyzeMembers([
                ("pkg/src/lib.rs", .rust, "", """
                mod a;
                pub mod types {
                    pub struct Token<T>(pub T);
                    impl std::ops::Deref for Token<u16> {
                        type Target = str;
                        fn deref(&self) -> &str { "  deref  " }
                    }
                }
                """),
                ("pkg/src/a.rs", .rust, "", """
                use crate::types;
                pub mod other { pub struct Token<T = ()>(pub T); }
                pub struct Own;
                pub trait Trait { fn trim(&self) -> &'static str; }
                #[path = "shared.rs"]
                mod implementation;
                """),
                ("pkg/src/main.rs", .rust, "", """
                use pkg::types;
                mod other {
                    pub trait Proj { type Item; }
                    impl Proj for u32 { type Item = pkg::types::Token<u8>; }
                    \(alias)
                }
                pub trait Trait { fn trim(&self) -> &'static str; }
                pub struct Own;
                #[path = "shared.rs"]
                mod imp;
                fn call(x: &pkg::types::Token<u16>) -> &str { x.trim() }
                fn main() {}
                """),
                (
                    "pkg/src/shared.rs",
                    .rust,
                    "",
                    "impl super::Trait for super::other::Token<u32> { fn trim(&self) -> &'static str { \"trait\" } }\n"
                )
            ])
            XCTAssertEqual(callEdges(in: report, from: ["call"]), ["call -> ?trim - added"], alias)
        }
    }

    /// The crate's root declares a generic `Token`, a `Trait` whose `fetch` takes `self`, and alternates of `m` that
    /// load `a.rs`, which gives `Token<u16>` an inherent `fetch` that borrows, and the empty `b.rs`, and it calls
    /// `fetch` on a `&Token<u16>` under `cfg(x)`. Its modules `one` and `two` include `shared.rs`, which implements
    /// `Trait` for `other::Token<u32>`: a struct of `one`'s, and in `two` an alias of the projection
    /// `<u32 as Proj>::Item`, which is `Token<u8>`. `rustc --edition 2021` builds the crate with `--cfg x` and
    /// without, and the run with `--cfg x`, the only configuration that compiles the call, prints that it reaches the
    /// inherent `fetch`. Without that alternate's method, only the impl for the projection alias would take the call,
    /// but the call reaches the method without such impls too, so it keeps that target.
    func testAMethodOfOneAlternateTakesACallThatOnlyAnImplForAProjectionAliasRivals() throws {
        let report = try analyzeMembers(Self.crate(
            root: """
            pub struct Token<T>(pub T);

            #[cfg(x)]
            #[path = "a.rs"]
            pub mod m;
            #[cfg(not(x))]
            #[path = "b.rs"]
            pub mod m;

            pub trait Trait { fn fetch(self) -> &'static str; }
            mod one;
            mod two;

            #[cfg(x)]
            pub fn call(x: &Token<u16>) -> &'static str { x.fetch() }
            """,
            files: [
                ("src/a.rs", "impl crate::Token<u16> { pub fn fetch(&self) -> &'static str { \"inherent\" } }\n"),
                ("src/b.rs", ""),
                (
                    "src/one.rs",
                    "pub mod other { pub struct Token<T = ()>(pub T); }\n" + Self.module("shared", as: "imp")
                ),
                ("src/two.rs", """
                pub trait Proj { type Item; }
                impl Proj for u32 { type Item = crate::Token<u8>; }
                pub mod other { pub type Token<T> = <T as super::Proj>::Item; }

                """ + Self.module("shared", as: "imp")),
                (
                    "src/shared.rs",
                    "impl crate::Trait for super::other::Token<u32> { fn fetch(self) -> &'static str { \"trait\" } }\n"
                )
            ]
        ))
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call"]), ["src/lib.rs call -> src/a.rs Token<u16>.fetch"])
    }

    /// The crate's root, which declares `Token` and alternates of `m` that load `a.rs` and `b.rs`.
    private static let root = """
    pub struct Token;

    #[cfg(x)]
    #[path = "a.rs"]
    pub mod m;
    #[cfg(not(x))]
    #[path = "b.rs"]
    pub mod m;

    """

    /// A file that implements its own trait for the root's `Token` and calls `Token::f()` and `token.g()`.
    private static let caller = """
    pub trait Make {
        fn f() -> &'static str;
        fn g(&self) -> &'static str;
    }

    impl Make for crate::Token {
        fn f() -> &'static str { "trait" }
        fn g(&self) -> &'static str { "trait" }
    }

    pub fn call() -> &'static str {
        crate::Token::f()
    }

    pub fn dot(token: &crate::Token) -> &'static str {
        token.g()
    }

    """

    /// A file that gives the root's `Token` an inherent `f` and `g`.
    private static let methods = """
    impl crate::Token {
        pub fn f() -> &'static str { "inherent" }
        pub fn g(&self) -> &'static str { "inherent" }
    }

    """

    /// The `mod` item that loads `<name>.rs` as `module`, or else as `name`, under `cfg(gate)` where there is a gate.
    private static func module(_ name: String, as module: String? = nil, gate: String? = nil) -> String {
        (gate.map { "#[cfg(\($0))]\n" } ?? "") + "#[path = \"\(name).rs\"]\npub mod \(module ?? name);\n"
    }

    /// A crate whose root's text is `root`, with `files`.
    private static func crate(root: String, files: [(String, String)]) -> [MemberSource] {
        [("src/lib.rs", .rust, "", root)] + files.map { ($0.0, .rust, "", $0.1) }
    }

    /// The edges from the callers whose short names are listed, each end named with the file that declares it.
    private static func fileEdges(in report: RevisionFlowDeltaReport, from callers: Set<String>) -> [String] {
        guard let graph = report.callGraph else { return [] }
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func name(_ id: StableID) -> String {
            guard let node = nodes[id] else { return "<missing>" }
            let short = String(node.name.prefix { $0 != "(" })
            return node.external ? "?\(short)" : "\(node.path ?? "") \(short)"
        }
        return graph.edges.filter { edge in
            nodes[edge.caller].map { callers.contains(String($0.name.prefix { $0 != "(" })) } == true
        }.map { "\(name($0.caller)) -> \(name($0.callee))" }.sorted()
    }
}
