@testable import FlowDeltaCore
import XCTest

final class PR62ScriptCleanupTests: XCTestCase {
    func testWidenedCleanupPreservesExceptionalPaths() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", PR60Script.prelude + "\n" + """
            function injected() {
                let item = new Slow();
                function* gen() { try { yield 0; } finally {} }
                const it = gen();
                function step() {
                    it.next();
                    try { it.throw(0); } catch { item = new Fast(); }
                }
                step();
                return item.charge();
            }
            function finalizer() {
                let item = new Slow();
                function* gen() { try { yield 0; } finally { throw 0; } }
                const it = gen();
                function step() {
                    it.next();
                    try { it.return(); } catch { item = new Fast(); }
                }
                step();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["finalizer", "injected"], members: ["charge"]),
            ["finalizer -> ?charge", "injected -> ?charge"]
        )
    }

    func testGeneratorCatchKeepsANormalControlOutcome() throws {
        let (body, flow) = try PR60Script.fixture("""
        function run() {
            function* gen() { try { yield 0; } catch {} }
            const it = gen();
            it.throw(0);
        }
        """)
        let (call, receiver) = try PR60Script.iteratorCall("it.throw(0)", in: body, flow: flow)
        let reference = try iteratorReference(receiver)
        let location = flow.iteratorLocation(reference)
        var replay = ScriptInvocationEffects(flow: flow, node: call, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        replay.recordIterator(.progress(.uncertain(nil, [])), at: location, site: call.id, state: &state)
        let continues = replay.controlIterator(
            receiver,
            method: "throw",
            at: call,
            state: &state,
            context: .init(active: [], mode: .completion),
            otherwise: nil
        )
        XCTAssertEqual(continues, true)
    }

    func testCapturedSynchronousReturnIsTruthy() throws {
        let (body, flow) = try PR60Script.fixture("""
        function run() {
            function* gen() { yield 0; }
            const it = gen();
            it.return();
        }
        """)
        let (call, receiver) = try PR60Script.iteratorCall("it.return()", in: body, flow: flow)
        let reference = try iteratorReference(receiver)
        let location = flow.iteratorLocation(reference)
        var replay = ScriptInvocationEffects(flow: flow, node: call, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        let frame = ScriptIteratorFact.Frame(statement: 0, scope: body.range.utf16Range, state: state)
        replay.recordIterator(.progress(.ready(frame)), at: location, site: call.id, state: &state)
        _ = replay.controlIterator(
            receiver,
            method: "return",
            at: call,
            state: &state,
            context: .init(active: [], mode: .completion, capturing: [call.id]),
            otherwise: nil
        )
        XCTAssertEqual(state.results[call.id], [.value(.truthy)])
    }

    private func iteratorReference(_ value: ScriptCallbackValue) throws -> ScriptIteratorFact.Reference {
        let reference: ScriptIteratorFact.Reference? = if case let .references(references, _) = value.iterator {
            references.first
        } else {
            nil
        }
        return try XCTUnwrap(reference)
    }
}
