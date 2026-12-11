@testable import FlowDeltaCore
import XCTest

final class PR64IteratorQueueTests: XCTestCase {
    func testTerminalOutcomesSurviveCallerJoins() throws {
        for (generator, branches) in [
            ("await 0;", "if (flag) { await p; } else { const q = it.next(); await q; }"),
            ("await 0; if (flag) return; yield 1;", "await p;")
        ] {
            let (body, flow) = try PR60Script.fixture("""
            async function run(flag) {
                let item = new Slow();
                async function* gen() { \(generator) }
                const it = gen();
                const p = it.next();
                \(branches)
                try { await p; } catch { item = new Unexpected(); }
            }
            """)
            var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
            var state = ScriptInvocationEffects.State(values: [:])
            XCTAssertTrue(replay.visit(
                body,
                state: &state,
                context: .init(active: [], mode: .completion, isAsync: true)
            ))
            XCTAssertFalse(PR60Script.types(in: state.writes).contains("Unexpected"))
        }
    }

    func testProtectedQueueRejectsItsThirdRequestAndDoesNotAliasOverflow() throws {
        let extra = (3 ... 12).map { "const p\($0) = it.next();" }.joined(separator: "\n")
        let (body, flow) = try PR60Script.fixture("""
        async function run() {
            async function* gen() { try { yield 0; yield 1; throw 2; } finally {} }
            const it = gen();
            const p0 = it.next();
            const p1 = it.next();
            const p2 = it.next();
            \(extra)
        }
        """)
        var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [], mode: .completion, isAsync: true)))
        let results = state.values.filter { $0.key.name.hasPrefix("p") }
        for (number, expected) in [(0, ScriptInvocationEffects.Exit.normal), (1, .normal), (2, .thrown)] {
            let result = try XCTUnwrap(results.first { $0.key.name == "p\(number)" }?.value.settlements?.first)
            guard case let .iteratorRequest(request) = result else { return XCTFail("Expected an admitted request") }
            XCTAssertEqual(request.number, number)
            XCTAssertEqual(replay.settleIteratorRequest(request, from: state).map(\.exit), [expected])
        }
        XCTAssertEqual(results.first { $0.key.name == "p12" }?.value.settlements, [.unknown])
    }

    func testExhaustionNeverRecordsAnUnexecutedAdvance() throws {
        let (body, flow) = try PR60Script.fixture("""
        function run() { async function* gen() { yield 0; throw 1; } }
        """)
        let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
        let source = try XCTUnwrap(generator.firstChild(fieldName: "body"))
        let reference = ScriptIteratorFact.Reference(creation: body.id, callable: generator.id)
        let job = ScriptInvocationEffects.IteratorReplay(
            body: source,
            location: flow.iteratorLocation(reference),
            site: body.id,
            canReplayPrefix: false,
            isAsync: true
        )
        let state = ScriptInvocationEffects.State(values: [:])
        let frame = ScriptIteratorFact.Frame(statement: 0, scope: source.range.utf16Range, state: state)
        let pending = ScriptIteratorFact.Pending(frame: frame, site: nil, origin: body.id, canStart: true, queued: 1)
        let first = ScriptInvocationEffects.IteratorRequest(iterator: reference, origin: body.id, number: 0, active: [])
        let second = ScriptInvocationEffects.IteratorRequest(
            iterator: reference,
            origin: body.id,
            number: 1,
            active: []
        )
        let sequence = try XCTUnwrap(flow.iteratorSchedules[source.id]?.statements)
        let context = ScriptInvocationEffects.Context(
            active: [],
            mode: .completion,
            isAsync: true,
            iteratorReplay: true
        )
        var limited = ScriptInvocationEffects(flow: flow, node: body, visitLimit: 3, atEntry: true)
        let paths = limited.drain(
            pending, advances: 1, replay: job, sequence: sequence, from: state, context: context, recording: reference
        )
        XCTAssertTrue(limited.exhausted)
        XCTAssertFalse(paths.isEmpty)
        for path in paths {
            XCTAssertNil(limited.capture(flow.iteratorRequestLocation(second), in: path.state)?.iterator)
            XCTAssertEqual(limited.settleIteratorRequest(first, from: path.state).map(\.exit), [.normal])
        }
        var full = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        let completed = full.drain(
            pending, advances: 1, replay: job, sequence: sequence, from: state, context: context, recording: reference
        )
        XCTAssertEqual(completed.map(\.exit), [.thrown])
    }
}
