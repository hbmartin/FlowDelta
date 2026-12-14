@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
@testable import FlowDeltaFlow
@testable import FlowDeltaParse
import XCTest

/// Rust data flow after PR #78: a `?` that leaves an awaited async block, and a `let … else` inside a block
/// expression.
final class PR78RustFlowTests: XCTestCase {
    /// A `?` in an awaited async block may end the block before its writes, so what reached the block reaches
    /// what follows it, beside what the block writes.
    func testATryInAnAwaitedAsyncBlockMayLeaveItBeforeItsWrites() throws {
        let flow = try rustFlow("""
        async fn f(mut v: u8) {
            let r = async { let x = g()?; v = x; Ok(()) }.await;
            black_box((r, v));
        }
        """)
        let awaited = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let r = async") })
        let later = "black_box((r, v));"
        XCTAssertEqual(flow.data, [
            "r: \(awaited) -> \(later)",
            "v: Entry -> \(later)",
            "v: \(awaited) -> \(later)"
        ])
    }

    /// A `?` after the block's writes leaves with them, and one outside any async block leaves the function, which
    /// keeps the statement's writes on the path that goes on.
    func testATryAfterTheWritesOrOutsideAnAsyncBlockKeepsThem() throws {
        let flow = try rustFlow("""
        async fn f(mut v: u8, mut w: u8) -> Result<(), E> {
            let r = async { v = 1; g()?; Ok(()) }.await;
            let s = { w = 2; g()? };
            black_box((r, s, v, w));
            Ok(())
        }
        """)
        let awaited = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let r = async") })
        let block = try XCTUnwrap(flow.labels.first { $0.hasPrefix("let s = {") })
        let later = "black_box((r, s, v, w));"
        XCTAssertEqual(flow.data, [
            "r: \(awaited) -> \(later)",
            "s: \(block) -> \(later)",
            "v: \(awaited) -> \(later)",
            "w: \(block) -> \(later)"
        ])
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
