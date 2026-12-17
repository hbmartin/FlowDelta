@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #108: a `mod` item that is a cycle on some ways to its file only, where alternate `#[path]`
/// declarations of one module load files.
final class PR108RustAlternateTests: XCTestCase {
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

    /// Two levels of alternate declarations of `m` and of `n` load `a.rs` or `b.rs`, and then `c.rs` or `d.rs`, as
    /// `m::n`. `c.rs` and `d.rs` declare alternates of `m` that load `a.rs` and `b.rs` again, under `cfg(any())`,
    /// which no configuration satisfies: `rustc --edition 2021 --crate-type lib` builds the crate with each of
    /// `--cfg a --cfg c`, `--cfg a`, `--cfg c` and neither. The analysis reads every `mod` item, so it follows the
    /// second level down to files that it has not yet loaded on the way, which makes ever longer module paths if a
    /// file met on one way down is forgotten on another. It stops at the files that each way has loaded, and the
    /// call that `c.rs` makes to the root's `root` reaches it.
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
