@testable import FlowDeltaCore
import XCTest

final class PR64CleanupSummaryTests: XCTestCase {
    func testNestedFinalizerSummaryPreservesBlockedAndCompletingPaths() throws {
        let (body, flow) = try PR60Script.fixture("""
        function run(flag) {
            async function* gen() {
                try { yield 0; } finally {
                    try { if (flag) await new Promise(() => {}); } finally {}
                }
            }
        }
        """)
        let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
        let source = try XCTUnwrap(generator.firstChild(fieldName: "body"))
        let outer = try XCTUnwrap(ScriptInvocationEffects.iteratorCleanup(in: source, throwing: false).max {
            $0.range.utf16Range.count < $1.range.utf16Range.count
        })
        let summary = ScriptIteratorPrefix(
            flow: flow,
            body: source,
            cleanup: [outer],
            isAsync: true,
            maximumTransfers: 500
        )
        XCTAssertTrue(summary.mayBlock)
        XCTAssertTrue(summary.mayFallThrough)
    }

    func testRejectedYieldPreviewsCatchBeforeAnyLaterAdvance() throws {
        let (body, flow) = try PR60Script.fixture("""
        async function run() {
            let item = new Slow();
            async function fail() { throw 1; }
            async function* gen() {
                try { yield fail(); item = new Unreachable(); } catch { item = new Caught(); }
            }
            const it = gen();
            const first = it.next();
            await 0;
        }
        """)
        var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [], mode: .completion, isAsync: true)))
        let writes = PR60Script.types(in: state.writes)
        XCTAssertTrue(writes.contains("Caught"))
        XCTAssertFalse(writes.contains("Unreachable"))
    }

    func testLexicalJumpIndexConsumesTheCleanupBudget() throws {
        for statements in [32, 128, 512, 2048] {
            let setup = String(repeating: "0;\n", count: statements)
            let (body, flow) = try PR60Script.fixture("""
            function run() {
                function* gen() { \(setup) try { yield 0; } finally {} }
            }
            """)
            let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
            let source = try XCTUnwrap(generator.firstChild(fieldName: "body"))
            let regions = ScriptInvocationEffects.iteratorCleanup(in: source, throwing: false)
            let small = ScriptIteratorPrefix(
                flow: flow,
                body: source,
                cleanup: regions,
                isAsync: false,
                maximumTransfers: 2
            )
            XCTAssertTrue(small.exhausted, "\(statements)")
            XCTAssertEqual(small.cleanupVisits, 2)
            XCTAssertEqual(small.visitedTransfers, 0)
        }
    }
}
