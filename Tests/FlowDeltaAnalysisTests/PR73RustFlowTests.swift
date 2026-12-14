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

    func testALabeledBreakResumesAfterItsBlock() throws {
        let flow = try rustFlow("""
        fn f(input: u8) {
            let pair = ('inner: { break 'inner 1u8; }, input);
            black_box(pair);
        }
        """)
        let pair = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let pair") })
        XCTAssertTrue(flow.data.contains("input: Entry -> \(pair)"))
    }

    func testOnlyReachableMatchArmsLetTheNextTupleOperandRun() throws {
        let source = """
        enum Void {}
        fn wildcard(input: u8) {
            let pair: ((), u8) = (match () { _ => return, _ => () }, input);
            black_box(pair);
        }
        fn guarded(input: u8, flag: bool) {
            let pair: ((), u8) = (match () { _ if flag => return, _ => () }, input);
            black_box(pair);
        }
        fn empty(input: u8, empty: Void) {
            let pair: ((), u8) = (match empty {}, input);
            black_box(pair);
        }
        fn transfer(input: u8) {
            let pair = ('out: { let _: u8 = match { break 'out 1u8; } {}; }, input);
            black_box(pair);
        }
        """
        for function in ["wildcard", "empty"] {
            let flow = try rustFlow(source, function: function)
            XCTAssertFalse(flow.data.contains { $0.hasPrefix("input:") }, function)
        }
        for function in ["guarded", "transfer"] {
            let flow = try rustFlow(source, function: function)
            let pair = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let pair") })
            XCTAssertTrue(flow.data.contains("input: Entry -> \(pair)"), function)
        }
    }

    func testConfigurationGatedMatchArmsKeepTheFallbackAndItsReads() throws {
        let source = """
        fn unguarded(input: u8) {
            let pair: ((), u8) = (match () { #[cfg(any())] _ => return, _ => () }, input);
            black_box(pair);
        }
        fn guarded(input: u8) {
            let pair: ((), u8) = (match () {
                #[cfg_attr(all(), cfg_attr(all(), cfg /* gate */ (any())))] _ if { return; } => (),
                _ => ()
            }, input);
            black_box(pair);
        }
        fn lint(input: u8) {
            let pair: ((), u8) = (match () {
                #[cfg_attr(all(), allow(unreachable_patterns))] _ => return,
                _ => ()
            }, input);
            black_box(pair);
        }
        """
        for function in ["unguarded", "guarded"] {
            let flow = try rustFlow(source, function: function)
            let pair = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let pair") })
            XCTAssertTrue(flow.data.contains("input: Entry -> \(pair)"), function)
        }
        let lint = try rustFlow(source, function: "lint")
        XCTAssertFalse(lint.data.contains { $0.hasPrefix("input:") })
    }

    func testConfigurationGatedGuardWritesArePossibleOnLaterArms() throws {
        let flow = try rustFlow("""
        fn f(input: u8, flag: bool) {
            let mut value = 0;
            let pair = (match () {
                #[cfg(feature = "extra")] _ if { value = input; flag } => return,
                _ => ()
            }, ());
            black_box((pair, value));
        }
        """)
        let pair = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let pair") })
        let later = "black_box((pair, value));"
        XCTAssertTrue(flow.data.contains("value: \(pair) -> \(later)"))
        XCTAssertTrue(flow.data.contains("value: let mut value = 0; -> \(later)"))
    }

    func testMatchGuardWritesSurviveIrrefutablePatternsAndLaterShadowing() throws {
        let source = """
        fn irrefutable(input: u8, flag: bool) {
            let mut changed = 0u8;
            let pair = (match 1 { mut _whole if { changed = input; flag } => (), _ => () }, ());
            black_box((pair, changed));
        }
        fn refutable(input: u8, flag: bool, value: Option<u8>) {
            let mut changed = 0u8;
            let pair = (match value { Some(_) if { changed = input; flag } => (), _ => () }, ());
            black_box((pair, changed));
        }
        fn shadowed(input: u8, flag: bool) {
            let mut changed = 0u8;
            let pair = (match 2u8 {
                _ if { changed = input; flag } => return,
                changed => { black_box(changed); }
            }, ());
            black_box((pair, changed));
        }
        """
        let later = "black_box((pair, changed));"
        for function in ["irrefutable", "refutable", "shadowed"] {
            let flow = try rustFlow(source, function: function)
            let pair = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let pair") })
            XCTAssertTrue(flow.data.contains("changed: \(pair) -> \(later)"), function)
            XCTAssertEqual(
                flow.data.contains("changed: let mut changed = 0u8; -> \(later)"),
                function == "refutable",
                function
            )
        }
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
