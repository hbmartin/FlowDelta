@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
@testable import FlowDeltaFlow
@testable import FlowDeltaParse
import XCTest

/// Rust data flow after PR #73: a `return` that leaves an async block, a `while` or a `loop` used as a value ends
/// neither the reads nor the writes of the statement around it.
final class PR73RustFlowTests: XCTestCase {
    /// An async block returns to itself, so the statement that creates it goes on to read what follows the block,
    /// and reads what the block captures; a write inside the block is the block's own.
    func testAReturnInAnAsyncBlockKeepsTheReadsAfterIt() throws {
        let flow = try rustFlow("""
        fn f(input: u8, captured: u8, mut changed: u8) {
            let pair = (async { if captured > 0 { return 1; } changed = 2; 0 }, input);
            let value = match () {
                _ => {
                    let future = async move { return captured; };
                    changed = input;
                    future
                }
            };
            black_box((pair, value, changed));
        }
        """)
        let pair = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let pair = (async") })
        let match = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let value = match") })
        let later = "black_box((pair, value, changed));"
        XCTAssertEqual(flow.data, [
            "captured: Entry -> \(pair)",
            "captured: Entry -> \(match)",
            "changed: \(match) -> \(later)",
            "input: Entry -> \(pair)",
            "input: Entry -> \(match)",
            "pair: \(pair) -> \(later)",
            "value: \(match) -> \(later)"
        ])
    }

    /// A `while` used as a value may run no iteration, so a `return` in its body ends nothing after it. PR #73
    /// fixed this; the test pins it.
    func testAReturnInAWhileUsedAsAValueKeepsTheReadsAfterIt() throws {
        let flow = try rustFlow("""
        fn f(flag: bool, input: u8, mut changed: u8) {
            let done = (while flag { changed = 1; return; }, input);
            black_box((done, changed));
        }
        """)
        let loop = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let done = (while flag") })
        let later = "black_box((done, changed));"
        XCTAssertEqual(flow.data, [
            "changed: Entry -> \(later)",
            "done: \(loop) -> \(later)",
            "flag: Entry -> \(loop)",
            "input: Entry -> \(loop)"
        ])
    }

    /// A `loop` whose body ends in a `return` still leaves through its own `break`, so the statement goes on after
    /// it, and what the body wrote may reach the uses that follow.
    func testALoopThatBreaksAndReturnsKeepsTheReadsAfterIt() throws {
        let flow = try rustFlow("""
        fn f(flag: bool, input: u8, mut changed: u8) {
            let value = (loop { changed = 1; if flag { break 1; } return; }, input);
            let labeled = ('outer: loop { for item in 0..3 { if flag { break 'outer item; } } return; }, input);
            black_box((value, labeled, changed));
        }
        """)
        let value = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let value = (loop") })
        let labeled = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let labeled = ('outer: loop") })
        let later = "black_box((value, labeled, changed));"
        XCTAssertEqual(flow.data, [
            "changed: \(value) -> \(later)",
            "flag: Entry -> \(value)",
            "flag: Entry -> \(labeled)",
            "input: Entry -> \(value)",
            "input: Entry -> \(labeled)",
            "labeled: \(labeled) -> \(later)",
            "value: \(value) -> \(later)"
        ].sorted())
    }

    /// A `break` of a nested loop, of a closure's loop or of an async block's loop, or one that names another label,
    /// does not leave the loop around it: a body that then returns ends the statement, as a bare `return` does.
    func testABreakOfANestedLoopOrClosureDoesNotLeaveTheLoopAroundIt() throws {
        for body in [
            "while flag { break; } return;",
            "for item in 0..2 { break; } return;",
            "loop { break; } return;",
            "let check = || loop { break; }; return;",
            "let later = async { loop { break; } }; return;",
            "'inner: { if flag { break 'inner; } } return;",
            "return; break;",
            "break return;",
            "fn nested() { loop { break; } } return;",
            "return;"
        ] {
            let flow = try rustFlow("""
            fn f(flag: bool, input: u8) {
                let value = (loop { \(body) }, input);
                black_box(value);
            }
            """)
            XCTAssertFalse(flow.data.contains { $0.hasPrefix("input:") }, "\(body): \(flow.data)")
        }
    }

    func testALabelShadowedByABlockDoesNotBreakTheLoop() throws {
        let flow = try rustFlow("""
        fn f(input: u8) {
            let pair = ('same: loop { 'same: { break 'same; } return; }, input);
            black_box(pair);
        }
        """)
        XCTAssertFalse(flow.data.contains { $0.hasPrefix("input:") })
    }

    func testAnAwaitedAsyncBlockPublishesCapturedWritesOnLocalReturn() throws {
        let flow = try rustFlow("""
        async fn f(input: u8, mut changed: u8) {
            let marker = (async { changed = input; return 1; }).await;
            black_box((marker, changed));
        }
        """)
        let marker = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let marker =") })
        let later = "black_box((marker, changed));"
        XCTAssertTrue(flow.data.contains("changed: \(marker) -> \(later)"))
        XCTAssertFalse(flow.data.contains("changed: Entry -> \(later)"))
    }

    private func rustFlow(_ source: String, function: String = "f") throws -> RustFlowData {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: source
        )
        let tree = try SourceSyntaxParser().parse(snapshot)
        let entity = try XCTUnwrap(SourceEntityExtractor().entities(in: tree).first { $0.name == function })
        let graph = try SourceControlFlowBuilder().build(for: entity, language: .rust)
        let data = try XCTUnwrap(DefUseBuilder().build(for: entity, graph: graph, language: .rust))
        let names = Dictionary(
            graph.nodes.map { ($0.id, $0.label.replacingOccurrences(of: "\n", with: " ")) },
            uniquingKeysWith: { first, _ in first }
        )
        return RustFlowData(
            labels: Set(names.values),
            data: data.edges.map { "\($0.symbol): \(names[$0.definition] ?? "?") -> \(names[$0.use] ?? "?")" }.sorted()
        )
    }
}

/// A Rust function's flow nodes, named by their one-line labels, and its def-use edges as `name: definition -> use`.
private struct RustFlowData {
    let labels: Set<String>
    let data: [String]
}
