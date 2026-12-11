@testable import FlowDeltaCore
import XCTest

final class PR63LogicalPromiseTests: XCTestCase {
    func testLogicalOperandsWithJoinedIteratorPromises() throws {
        for (value, operation, takesRight) in [
            ("false", "||", true),
            ("null", "??", true),
            ("false", "??", false),
            ("false", "&&", true)
        ] {
            let (body, flow) = try PR60Script.fixture("""
            async function run(flag) {
                let item = new Slow();
                async function* gen() { yield 0; }
                const it = gen();
                function reset() { item = new Fast(); return false; }
                let p;
                if (flag) { p = it.next(); } else { p = \(value); }
                await (p \(operation) reset());
            }
            """)
            var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
            var state = ScriptInvocationEffects.State(values: [:])
            XCTAssertTrue(replay.visit(
                body,
                state: &state,
                context: .init(active: [], mode: .completion, isAsync: true)
            ))
            XCTAssertEqual(PR60Script.types(in: state.writes).contains("Fast"), takesRight, "\(value) \(operation)")
        }
    }

    func testUnknownPromiseSettlementKeepsTruthyOperand() throws {
        let (body, flow) = try PR60Script.fixture("""
        async function run(p) { await p; }
        """)
        let identifier = try XCTUnwrap(body.descendants.last { $0.kind == "identifier" && $0.text == "p" })
        let scope = try XCTUnwrap(flow.binding("p", at: identifier.range.start.utf16Offset)?.scriptScope)
        let location = ScriptReceiverFlow.Location(name: "p", scope: scope)
        let promise = ScriptCallbackValue(truth: .truthy, settlements: [.unknown])
        let replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [location: promise])
        XCTAssertEqual(replay.operandResults(of: identifier, in: &state), [.promise(.unknown)])
        state.values[location] = promise.joined(with: .init(truth: .falsy)).joined(with: .init(truth: .nullish))
        XCTAssertEqual(
            replay.operandResults(of: identifier, in: &state), [.promise(.unknown), .value(.falsy), .value(.nullish)]
        )
    }
}
