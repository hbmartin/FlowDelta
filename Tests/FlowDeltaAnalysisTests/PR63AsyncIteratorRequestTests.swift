@testable import FlowDeltaCore
import XCTest

final class PR63AsyncIteratorRequestTests: XCTestCase {
    func testOrdinaryDrainsPreserveSavedAdvanceSettlements() throws {
        let (body, flow) = try PR60Script.fixture("""
        async function run() {
            async function* gen() { yield 0; yield 1; yield 2; }
            const it = gen();
            await it.next();
        }
        """)
        let (call, receiver) = try PR60Script.iteratorCall("it.next()", in: body, flow: flow)
        guard case let .references(references, true) = receiver.iterator else {
            return XCTFail("Expected a known iterator")
        }
        let iterator = try XCTUnwrap(references.first)
        let location = flow.iteratorLocation(iterator)
        let request = ScriptInvocationEffects.IteratorRequest(
            iterator: iterator,
            origin: body.id,
            number: 0,
            active: []
        )
        var replay = ScriptInvocationEffects(flow: flow, node: call, atEntry: true)

        for queued in 0 ... 1 {
            var state = ScriptInvocationEffects.State(values: [:])
            let frame = ScriptIteratorFact.Frame(statement: 0, scope: body.range.utf16Range, state: state)
            let pending = ScriptIteratorFact.Pending(
                frame: frame, site: nil, origin: body.id, canStart: true, queued: queued
            )
            replay.recordIterator(.progress(.pending(pending)), at: location, site: body.id, state: &state)

            let first = try XCTUnwrap(replay.settleIteratorRequest(request, from: state).first)
            XCTAssertEqual(first.exit, .normal)
            XCTAssertEqual(replay.settleIteratorRequest(request, from: first.state).map(\.exit), [.normal])

            _ = replay.advanceIterator(
                receiver,
                at: call,
                state: &state,
                context: .init(active: [], mode: .completion, awaiting: [call.id])
            )
            XCTAssertEqual(replay.settleIteratorRequest(request, from: state).map(\.exit), [.normal])
        }
    }

    func testReawaitingSavedAdvanceAliasDoesNotReachCatch() throws {
        let (body, flow) = try PR60Script.fixture("""
        async function run() {
            let item = new Slow();
            async function* gen() { yield 0; yield 1; yield 2; }
            const it = gen();
            const first = it.next();
            const alias = first;
            await first;
            try { await alias; } catch { item = new Unexpected(); }
        }
        """)
        var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [], mode: .completion, isAsync: true)))
        XCTAssertFalse(PR60Script.types(in: state.writes).contains("Unexpected"))
    }
}
