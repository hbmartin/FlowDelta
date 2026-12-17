@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #106: alternate files that `#[path]` declarations of one module load, where alternates
/// at every level load the same files below them, and where a file compiles under either of two choices.
final class PR106RustAlternateTests: XCTestCase {
    /// At each of fourteen levels, alternate declarations of `next`, gated by opposite configuration predicates,
    /// load `a<level>.rs` and `b<level>.rs` by `#[path]`, and both files of a level load the same two files of the
    /// next one. So the way down to a file of the last level can go through either file of each level above it, and
    /// the crate's 29 files have thousands of such ways. Each file of the last level defines `f` and calls it, and only
    /// one of them compiles, with its own `f`, so each call reaches the `f` of its own file, as Cargo builds either
    /// configuration. The analysis keeps only what every way to a file agrees on, so it reads the crate in well under
    /// a second, where comparing every way to one file with every way to the other took minutes. The test counts the
    /// processor time of the process, which a loaded machine stretches far less than the time on the clock.
    func testAlternatesThatLoadTheSameFilesAtEveryLevelResolveQuickly() throws {
        let levels = 14
        func alternates(_ level: Int) -> String {
            """
            #[cfg(a)]
            #[path = "a\(level).rs"]
            pub mod next;
            #[cfg(not(a))]
            #[path = "b\(level).rs"]
            pub mod next;

            """
        }
        var sources: [MemberSource] = [("src/lib.rs", .rust, "", alternates(1))]
        for level in 1 ... levels {
            let body = level == levels ? Self.ownCall : alternates(level + 1)
            sources += [("src/a\(level).rs", .rust, "", body), ("src/b\(level).rs", .rust, "", body)]
        }
        XCTAssertEqual(sources.count, 29)
        let start = Self.processorTime()
        let report = try analyzeMembers(sources)
        XCTAssertLessThan(Self.processorTime() - start, 5)
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call"]), [
            "src/a14.rs call -> src/a14.rs f",
            "src/b14.rs call -> src/b14.rs f"
        ])
    }

    /// Alternate declarations of `m` load `a.rs` and `b.rs`. `a.rs` loads `x.rs` as `m::n::k` through `e.rs`, and
    /// `b.rs` declares alternates of `n`, where `c.rs` loads `x.rs` as `m::n::k` too and `d.rs` loads `y.rs` as it.
    /// So `x.rs` compiles where `a.rs` does or `c.rs` does, and `y.rs` only where `b.rs` and `d.rs` both do: they
    /// never compile together, though no single choice of file tells them apart. The analysis keeps only what every
    /// way to a file agrees on, and no way to `x.rs` agrees with another on any choice, so it cannot tell that the
    /// two never compile together. Each file's `f` stays a candidate for the other's call of `f`, and each call has
    /// no single target, rather than reaching another file's `f`.
    func testAFileThatEitherOfTwoChoicesLoadsStaysACandidate() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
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
            ("src/d.rs", .rust, "", "#[path = \"y.rs\"]\npub mod k;\n"),
            ("src/x.rs", .rust, "", Self.ownCall),
            ("src/y.rs", .rust, "", Self.ownCall)
        ])
        XCTAssertEqual(Self.fileEdges(in: report, from: ["call"]), [
            "src/x.rs call -> ?f",
            "src/y.rs call -> ?f"
        ])
    }

    /// A module body that defines `f` and calls it by its bare name.
    private static let ownCall = "pub fn f() {}\npub fn call() { f() }\n"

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
