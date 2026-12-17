@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #108: where alternate `#[path]` declarations of one module load files, the calls of a
/// file whose ways down disagree on those files, and a `mod` item that is a cycle on some ways to its file only.
final class PR108RustAlternateTests: XCTestCase {
    /// Alternate declarations of `m` load `a.rs` and `b.rs`. `a.rs` loads `x.rs` as `m::n::k` through `e.rs`, and
    /// `b.rs` declares alternates of `n`, where `c.rs` loads `x.rs` as `m::n::k` too and `d.rs` loads `y.rs` as it.
    /// `x.rs` implements its own trait for the root's `Token` and calls `Token::f()`, and `y.rs` gives `Token` an
    /// inherent `f`, which rustc would choose over the trait's. `rustc --edition 2021 --crate-type lib` builds the
    /// crate with `--cfg x --cfg y`, with `--cfg x`, with `--cfg y` and with neither: `x.rs` compiles in the first
    /// three and `y.rs` in the last, so the call in `x.rs` always reaches the trait's `f` in `x.rs`. No single choice
    /// of file tells the two files apart, so the analysis cannot tell that they never compile together, and the
    /// inherent `f`, which would win if they did, leaves the call with no single target rather than reaching
    /// `y.rs`. The call in `y.rs` reaches its own inherent `f`, which wins whether or not `x.rs` compiles with it.
    func testAnInherentImplThatMayNotCompileWithTheCallerDoesNotOutrankItsTraitImpl() throws {
        let report = try analyzeMembers(Self.disjunctiveTokens)
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call"]), [
            "src/x.rs call -> ?f",
            "src/y.rs call -> src/y.rs Token.f"
        ])
    }

    /// The crate of `testAnInherentImplThatMayNotCompileWithTheCallerDoesNotOutrankItsTraitImpl`, where each of
    /// `x.rs` and `y.rs` also calls `g` on a `&Token`: rustc reaches the trait's `g` in `x.rs` and the inherent `g`
    /// in `y.rs`. A method call probes the inherent `g` first too, so the call in `x.rs` has no single target.
    func testAnInherentMethodThatMayNotCompileWithTheCallerDoesNotOutrankItsTraitMethod() throws {
        let report = try analyzeMembers(Self.disjunctiveTokens)
        XCTAssertEqual(Self.fileEdges(in: report, from: ["dot"]), [
            "src/x.rs dot -> ?g",
            "src/y.rs dot -> src/y.rs Token.g"
        ])
    }

    /// The crate's root implements two traits for `Token`, each with an `f`, and `x.rs` imports one of them and calls
    /// `Token::f()`, while `y.rs` gives `Token` an inherent `f`, in the files of
    /// `testAnInherentImplThatMayNotCompileWithTheCallerDoesNotOutrankItsTraitImpl`. `rustc --edition 2021
    /// --crate-type lib` builds the crate with `--cfg x --cfg y`, with `--cfg x`, with `--cfg y` and with neither,
    /// and the call reaches the imported trait's `f` wherever `x.rs` compiles. The analysis does not tell the two
    /// traits' `f` apart for a call by the type's path, but the inherent `f`, which may not compile with `x.rs`, does
    /// not settle that either, so the call has no single target.
    func testAnInherentImplThatMayNotCompileWithTheCallerDoesNotSettleOtherCandidates() throws {
        let report = try analyzeMembers(Self.disjunctive(
            root: """
            pub struct Token;

            pub trait One {
                fn f();
            }

            pub trait Two {
                fn f();
            }

            impl One for Token {
                fn f() {}
            }

            impl Two for Token {
                fn f() {}
            }
            """,
            x: "use crate::One;\n\npub fn call() {\n    crate::Token::f()\n}\n",
            y: "impl crate::Token {\n    pub fn f() {}\n}\n"
        ))
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call"]), ["src/x.rs call -> ?f"])
    }

    /// In the files of `testAnInherentImplThatMayNotCompileWithTheCallerDoesNotOutrankItsTraitImpl`, the crate's
    /// root implements a trait with an `f` for `Token`, `d.rs` gives `Token` an inherent `f`, and `y.rs`, which only
    /// `d.rs` loads, calls `Token::f()`. `rustc --edition 2021 --crate-type lib` builds the crate with `--cfg x --cfg
    /// y`, with `--cfg x`, with `--cfg y` and with neither, and with neither the call reaches the inherent `f`. The
    /// one way to each of `d.rs` and `y.rs` loads `b.rs` and `d.rs` for the alternates, so the two compile together,
    /// and the inherent `f` takes the call, though the ways to `x.rs` disagree on the alternates.
    func testFilesThatEveryWayLoadsThroughTheSameAlternatesCompileTogether() throws {
        let report = try analyzeMembers(Self.disjunctive(
            root: """
            pub struct Token;

            pub trait Make {
                fn f();
            }

            impl Make for Token {
                fn f() {}
            }
            """,
            x: "pub fn other() {}\n",
            y: "pub fn call() {\n    crate::Token::f()\n}\n",
            dFile: "#[path = \"y.rs\"]\npub mod k;\n\nimpl crate::Token {\n    pub fn f() {}\n}\n"
        ))
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call"]), ["src/y.rs call -> src/d.rs Token.f"])
    }

    /// Alternate declarations of `m` load `p.rs` and `q.rs`. `q.rs` loads `x.rs` as `m::n`, and `p.rs` declares
    /// alternates of `n` that load `x.rs` and `w.rs`. `x.rs` and `w.rs` each load `f.rs` as `m::n::o`, and `f.rs`
    /// loads `x.rs` as `k` and calls `k::helper()`, which `x.rs` defines. Configuration predicates keep `x.rs` from
    /// loading itself through `f.rs`: `rustc --edition 2021 --crate-type lib` builds the crate with `--cfg a
    /// --cfg b`, with `--cfg a`, with `--cfg b` and with neither, and with `--cfg a` alone `f.rs` loads `x.rs` and the
    /// call reaches its `helper`. Two of the ways to `f.rs` go through `x.rs`, where loading `x.rs` again is a cycle,
    /// and the third goes through `w.rs`, where it is not, so `f.rs` loads `x.rs` as `m::n::o::k` and the call
    /// reaches its `helper`, whichever of the three ways the analysis follows first.
    func testAModItemThatOnlySomeWaysToItsFileCycleThroughIsFollowed() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            #[cfg(a)]
            #[path = "p.rs"]
            pub mod m;
            #[cfg(not(a))]
            #[path = "q.rs"]
            pub mod m;
            """),
            ("src/p.rs", .rust, "", """
            #[cfg(b)]
            #[path = "x.rs"]
            pub mod n;
            #[cfg(not(b))]
            #[path = "w.rs"]
            pub mod n;
            """),
            ("src/q.rs", .rust, "", "#[path = \"x.rs\"]\npub mod n;\n"),
            ("src/w.rs", .rust, "", "#[path = \"f.rs\"]\npub mod o;\n"),
            ("src/x.rs", .rust, "", """
            #[cfg(any(not(a), b))]
            #[path = "f.rs"]
            pub mod o;

            pub fn helper() {}
            """),
            ("src/f.rs", .rust, "", """
            #[cfg(all(a, not(b)))]
            #[path = "x.rs"]
            pub mod k;

            #[cfg(all(a, not(b)))]
            pub fn call() {
                k::helper()
            }
            """)
        ])
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call"]), ["src/f.rs call -> src/x.rs helper"])
    }

    /// Alternate declarations of `m` load `a.rs` and `b.rs`, and each of those declares alternates of `n` that load
    /// `c.rs` and `d.rs`. `c.rs` and `d.rs` declare alternates of `m` that load `a.rs` and `b.rs` again, under
    /// `cfg(any())`, which no configuration satisfies: `rustc --edition 2021 --crate-type lib` builds the crate with
    /// `--cfg a --cfg c`, with `--cfg a`, with `--cfg c` and with neither. The analysis reads every `mod` item, so on
    /// the way through `a.rs` it loads `b.rs` below `c.rs`, and on the way through `b.rs` it loads `a.rs` there.
    /// Checked only against the files that every way to it has loaded, each would load the other again further down,
    /// and so on without end. Each way stops where it would load one of its own files again instead, and the call
    /// that `c.rs` makes to the root's `root` reaches it.
    func testAlternatesThatLoadTheirAncestorsAgainEndWhereEachWayRepeatsAFile() throws {
        func alternates(_ module: String, _ first: String, _ second: String, gates: (String, String)) -> String {
            """
            #[cfg(\(gates.0))]
            #[path = "\(first).rs"]
            pub mod \(module);
            #[cfg(\(gates.1))]
            #[path = "\(second).rs"]
            pub mod \(module);

            """
        }
        let outer = alternates("m", "a", "b", gates: ("a", "not(a)"))
        let inner = alternates("n", "c", "d", gates: ("c", "not(c)"))
        let back = alternates("m", "a", "b", gates: ("any()", "any()"))
        let start = Self.processorTime()
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", outer + "pub fn root() {}\n"),
            ("src/a.rs", .rust, "", inner),
            ("src/b.rs", .rust, "", inner),
            ("src/c.rs", .rust, "", back + "pub fn call() {\n    crate::root()\n}\n"),
            ("src/d.rs", .rust, "", back)
        ])
        XCTAssertLessThan(Self.processorTime() - start, 5)
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call"]), ["src/c.rs call -> src/lib.rs root"])
    }

    /// The crate of `testAnInherentImplThatMayNotCompileWithTheCallerDoesNotOutrankItsTraitImpl`: `x.rs` implements
    /// its trait `Make` for `Token` and calls `Token::f()` and `token.g()`, and `y.rs` gives `Token` an inherent `f`
    /// and `g` and calls them the same way.
    private static let disjunctiveTokens = disjunctive(
        root: "pub struct Token;\n",
        x: """
        pub trait Make {
            fn f();
            fn g(&self);
        }

        impl Make for crate::Token {
            fn f() {}
            fn g(&self) {}
        }

        pub fn call() {
            crate::Token::f()
        }

        pub fn dot(token: &crate::Token) {
            token.g()
        }
        """,
        y: """
        impl crate::Token {
            pub fn f() {}
            pub fn g(&self) {}
        }

        pub fn call() {
            crate::Token::f()
        }

        pub fn dot(token: &crate::Token) {
            token.g()
        }
        """
    )

    /// A crate whose root, after `root`, declares alternates of `m` that load `a.rs` and `b.rs`. `a.rs` loads `x.rs`
    /// as `m::n::k` through `e.rs`, and `b.rs` declares alternates of `n`, where `c.rs` loads `x.rs` as `m::n::k` too
    /// and `d.rs`, which `dFile` is the text of, loads `y.rs` as it.
    private static func disjunctive(
        root: String, x: String, y: String, dFile: String = "#[path = \"y.rs\"]\npub mod k;\n"
    ) -> [MemberSource] {
        [
            ("src/lib.rs", .rust, "", root + """

            #[cfg(x)]
            #[path = "a.rs"]
            pub mod m;
            #[cfg(not(x))]
            #[path = "b.rs"]
            pub mod m;
            """),
            ("src/a.rs", .rust, "", "#[path = \"e.rs\"]\npub mod n;\n"),
            ("src/e.rs", .rust, "", "#[path = \"x.rs\"]\npub mod k;\n"),
            ("src/b.rs", .rust, "", """
            #[cfg(y)]
            #[path = "c.rs"]
            pub mod n;
            #[cfg(not(y))]
            #[path = "d.rs"]
            pub mod n;
            """),
            ("src/c.rs", .rust, "", "#[path = \"x.rs\"]\npub mod k;\n"),
            ("src/d.rs", .rust, "", dFile),
            ("src/x.rs", .rust, "", x),
            ("src/y.rs", .rust, "", y)
        ]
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

    /// The processor time that every thread of the test's process has run for, in seconds.
    private static func processorTime() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
}
