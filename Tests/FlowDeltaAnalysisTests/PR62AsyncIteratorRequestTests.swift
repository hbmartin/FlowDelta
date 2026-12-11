@testable import FlowDeltaCore
import XCTest

final class PR62AsyncIteratorRequestTests: XCTestCase {
    func testReturnArgumentRejectionIsOnlyAdoptedByAsyncGenerators() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", PR60Script.prelude + "\n" + """
            async function possible(p) {
                let item = new Slow();
                async function* gen() { yield 0; }
                const it = gen();
                async function step() {
                    try { await it.return(p); } catch { item = new Fast(); }
                }
                await step();
                return item.charge();
            }
            async function fulfilled() {
                let item = new Slow();
                async function* gen() { yield 0; }
                const it = gen();
                async function step() {
                    try { await it.return(0); } catch { item = new Fast(); }
                }
                await step();
                return item.charge();
            }
            function synchronous(p) {
                let item = new Slow();
                function* gen() { yield 0; }
                const it = gen();
                function step() {
                    try { it.return(p); } catch { item = new Fast(); }
                }
                step();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["fulfilled", "possible", "synchronous"], members: ["charge"]),
            ["fulfilled -> Slow.charge @ use.js", "possible -> ?charge", "synchronous -> Slow.charge @ use.js"]
        )
    }

    func testQueuedCloseKeepsItsOwnOutcomeAcrossDifferentAwaitOrders() throws {
        for queued in 0 ... 1 {
            let prefix = queued == 0 ? "yield 0;" : "yield 0; yield 1;"
            let (body, flow) = try PR60Script.fixture("""
            function run() {
                let item = new Slow();
                async function* gen() { \(prefix) item = new Fast(); yield 2; }
                const it = gen();
                it.return(p);
                it.next();
            }
            """)
            let (closeCall, receiver) = try PR60Script.iteratorCall("it.return(p)", in: body, flow: flow)
            let (nextCall, _) = try PR60Script.iteratorCall("it.next()", in: body, flow: flow)
            guard case let .references(references, true) = receiver.iterator else {
                return XCTFail("Expected a known iterator")
            }
            let iterator = try XCTUnwrap(references.first)
            let location = flow.iteratorLocation(iterator)
            var replay = ScriptInvocationEffects(flow: flow, node: closeCall, atEntry: true)
            var initial = ScriptInvocationEffects.State(values: [:])
            let frame = ScriptIteratorFact.Frame(statement: 0, scope: body.range.utf16Range, state: initial)
            let pending = ScriptIteratorFact.Pending(
                frame: frame,
                site: nil,
                origin: body.id,
                canStart: true,
                queued: queued
            )
            replay.recordIterator(.progress(.pending(pending)), at: location, site: body.id, state: &initial)
            _ = replay.controlIterator(
                receiver,
                method: "return",
                at: closeCall,
                state: &initial,
                context: .init(active: [], mode: .completion, capturing: [closeCall.id]),
                otherwise: nil,
                returnSettlements: [.rejected]
            )
            _ = replay.advanceIterator(
                receiver,
                at: nextCall,
                state: &initial,
                context: .init(active: [], mode: .completion, capturing: [nextCall.id])
            )
            let first = ScriptInvocationEffects.IteratorRequest(
                iterator: iterator, origin: body.id, number: 0, active: []
            )
            let close = try request(at: closeCall.id, in: initial)
            let after = try request(at: nextCall.id, in: initial)
            XCTAssertEqual(close.number, queued + 1)
            XCTAssertEqual(after.number, queued + 2)

            for firstObserved in [first, close, after] {
                let initialPath = try XCTUnwrap(replay.settleIteratorRequest(firstObserved, from: initial).only)
                XCTAssertEqual(initialPath.exit, firstObserved == close ? .thrown : .normal)
                if firstObserved == first {
                    guard case let .pending(remaining) = replay.iteratorProgress(at: location, state: initialPath.state)
                    else { return XCTFail("Earlier advance lost the queued close") }
                    XCTAssertEqual(remaining.tail, [.control(.returning([.rejected])), .advance])
                }
                let later = try XCTUnwrap(replay.settleIteratorRequest(after, from: initialPath.state).only)
                XCTAssertEqual(later.exit, .normal)
                guard case .complete = replay.iteratorProgress(at: location, state: later.state) else {
                    return XCTFail("An advance after the close reopened the iterator")
                }
                XCTAssertTrue(PR60Script.types(in: later.state.writes).isEmpty)
                XCTAssertEqual(replay.settleIteratorRequest(close, from: later.state).map(\.exit), [.thrown])
                XCTAssertEqual(replay.settleIteratorRequest(first, from: later.state).map(\.exit), [.normal])
            }
        }
    }

    func testReplayAwaitsSavedRequestAliasesWithoutBorrowingTheirRejection() throws {
        let (body, flow) = try PR60Script.fixture("""
        async function run() {
            let item = new Slow();
            async function rejected() { throw 0; }
            async function* gen() { yield 0; item = new Unexpected(); yield 1; }
            const it = gen();
            const first = it.next();
            const closing = it.return(rejected());
            const after = it.next();
            const alias = closing;
            try { await after; } catch { item = new Unexpected(); }
            try { await alias; } catch { item = new Fast(); }
            try { await first; } catch { item = new Unexpected(); }
        }
        """)
        var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [], mode: .completion, isAsync: true)))
        let reached = PR60Script.types(in: state.writes)
        XCTAssertTrue(reached.contains("Fast"))
        XCTAssertFalse(reached.contains("Unexpected"))
    }

    private func request(at site: StableID, in state: ScriptInvocationEffects.State) throws
        -> ScriptInvocationEffects.IteratorRequest
    {
        let result = try XCTUnwrap(state.results[site]?.first)
        let request: ScriptInvocationEffects
            .IteratorRequest? = if case let .promise(.iteratorRequest(request)) = result
        {
            request
        } else {
            nil
        }
        return try XCTUnwrap(request)
    }
}

private extension Array {
    var only: Element? {
        count == 1 ? first : nil
    }
}
