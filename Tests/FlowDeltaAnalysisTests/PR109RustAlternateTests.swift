@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust resolution after PR #109: files that every alternate `#[path]` file of a module loads alike.
final class PR109RustAlternateTests: XCTestCase {
    /// Alternate declarations of `m` load `a.rs` and `b.rs`, and each loads `caller.rs` as `m::caller` and
    /// `methods.rs` as `m::methods`. `caller.rs` implements its own trait for the root's `Token` and calls
    /// `Token::f()` and `token.g()`, and `methods.rs` gives `Token` an inherent `f` and `g`. `rustc --edition 2021`
    /// builds the crate with `--cfg x` and without, and a run of each asserts that both calls reach the inherent
    /// methods. Whichever alternate compiles, both files compile with it, so they compile together, and the inherent
    /// methods take the calls.
    func testFilesThatEveryAlternateLoadsCompileTogether() throws {
        let report = try analyzeMembers(Self.sharedLoads)
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call", "dot"]), [
            "src/caller.rs call -> src/methods.rs Token.f",
            "src/caller.rs dot -> src/methods.rs Token.g"
        ])
    }

    /// Alternate declarations of `m` load `a.rs` and `b.rs`, and `a.rs` declares alternates of `n` that load `c.rs`
    /// and `d.rs`, each of which loads `caller.rs` as `m::n::caller` and `methods.rs` as `m::n::methods`. `b.rs`
    /// loads `other.rs`, which gives the root's `Token` an inherent `g`, and `methods.rs` gives it an inherent `f`.
    /// `caller.rs` implements its own trait for `Token` and calls `Token::f()` and `token.g()`. `rustc --edition
    /// 2021` builds the crate with `--cfg x --cfg y`, with `--cfg x`, with `--cfg y` and with neither, and each run
    /// asserts that, wherever `caller.rs` compiles, its calls reach the inherent `f` and the trait's `g`. Whichever of
    /// `c.rs` and `d.rs` compiles, `caller.rs` and `methods.rs` compile with it, so they compile together, but only
    /// where `a.rs` does, and so never with `other.rs`.
    func testFilesThatEveryAlternateOfAnInnerModuleLoadsKeepTheOuterChoice() throws {
        let report = try analyzeMembers(Self.crate(
            files: [
                (
                    "src/a.rs",
                    "#[cfg(y)]\n#[path = \"c.rs\"]\npub mod n;\n#[cfg(not(y))]\n#[path = \"d.rs\"]\npub mod n;\n"
                ),
                ("src/b.rs", "#[path = \"other.rs\"]\npub mod other;\n"),
                ("src/c.rs", Self.loads),
                ("src/d.rs", Self.loads),
                ("src/other.rs", "impl crate::Token {\n    pub fn g(&self) {}\n}\n")
            ],
            methods: "impl crate::Token {\n    pub fn f() {}\n}\n"
        ))
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call", "dot"]), [
            "src/caller.rs call -> src/methods.rs Token.f",
            "src/caller.rs dot -> src/caller.rs <Token as Make>.g"
        ])
    }

    /// The `mod` items that load `caller.rs` as `caller` and `methods.rs` as `methods`.
    private static let loads = "#[path = \"caller.rs\"]\npub mod caller;\n#[path = \"methods.rs\"]\npub mod methods;\n"

    /// The crate of `testFilesThatEveryAlternateLoadsCompileTogether`.
    private static let sharedLoads = crate(
        files: [("src/a.rs", loads), ("src/b.rs", loads)],
        methods: "impl crate::Token {\n    pub fn f() {}\n    pub fn g(&self) {}\n}\n"
    )

    /// A crate whose root declares `Token` and alternates of `m` that load `a.rs` and `b.rs`, with `files`,
    /// `methods.rs`, whose text is `methods`, and `caller.rs`, which implements its own trait for `Token` and calls
    /// `Token::f()` and `token.g()`.
    private static func crate(files: [(String, String)], methods: String) -> [MemberSource] {
        [
            ("src/lib.rs", .rust, "", """
            pub struct Token;

            #[cfg(x)]
            #[path = "a.rs"]
            pub mod m;
            #[cfg(not(x))]
            #[path = "b.rs"]
            pub mod m;
            """),
            ("src/caller.rs", .rust, "", """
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
            """),
            ("src/methods.rs", .rust, "", methods)
        ] + files.map { ($0.0, .rust, "", $0.1) }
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
