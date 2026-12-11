@testable import FlowDeltaCore
import XCTest

final class PR61ScriptReplayTests: XCTestCase {
    func testWidenedSynchronousAdvancePreservesReachableThrows() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() {} }
            class Fast { charge() {} }
            function conditional(flag) {
                let item = new Slow();
                function* gen() { if (flag) yield 0; throw 0; }
                const it = gen();
                function step() {
                    try { it.next(); }
                    catch { item = new Fast(); }
                }
                step();
                return item.charge();
            }
            function firstAdvance() {
                let item = new Slow();
                function* gen() { if (true) yield 0; throw 0; }
                const it = gen();
                function step() {
                    try { it.next(); }
                    catch { item = new Fast(); }
                }
                step();
                return item.charge();
            }
            function laterAdvance() {
                let item = new Slow();
                function* gen() { if (true) yield 0; throw 0; }
                const it = gen();
                function step() {
                    it.next();
                    try { it.next(); }
                    catch { item = new Fast(); }
                }
                step();
                return item.charge();
            }
            function mixed(useSync, shouldYield) {
                let item = new Slow();
                function* sync() { if (shouldYield) yield 0; throw 0; }
                async function* delayed() { yield 0; }
                const it = useSync ? sync() : delayed();
                function step() {
                    try { it.next(); }
                    catch { item = new Fast(); }
                }
                step();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report, callers: ["conditional", "firstAdvance", "laterAdvance", "mixed"], members: ["charge"]
            ),
            [
                "conditional -> ?charge",
                "firstAdvance -> Slow.charge @ use.js",
                "laterAdvance -> ?charge",
                "mixed -> ?charge"
            ]
        )
    }

    func testLogicalAwaitRejectionIncludesProgressWithoutDetachedWrites() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() {} }
            class Fast { charge() {} }
            async function logical(p) {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); yield 1; }
                const it = gen();
                void it.next();
                try {
                    await (true && p);
                } catch {
                    void it.next();
                    return item.charge();
                }
            }
            async function plain(p) {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); yield 1; }
                const it = gen();
                void it.next();
                try {
                    await p;
                } catch {
                    void it.next();
                    return item.charge();
                }
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["logical", "plain"], members: ["charge"]),
            ["logical -> ?charge", "plain -> ?charge"]
        )
    }

    func testOrderedAwaitResumptionUsesFeasibleResultCalls() throws {
        for (operand, ordered) in [
            ("false && side()", true), ("true && side()", false), ("side() || []", false)
        ] {
            let (body, _) = try PR60Script.fixture("""
            async function run() {
                await (\(operand));
                item = new Final();
            }
            """)
            let site = try XCTUnwrap(body.descendants.first { $0.kind == "await_expression" })
            let suffix = ScriptInvocationEffects.statements(after: site.range.start.utf16Offset, in: body)
            XCTAssertEqual(suffix?.first?.text, ordered ? "item = new Final();" : nil, operand)
        }
    }

    func testWidenedDelegationIncludesCallsFromEitherFeasibleResultOperand() throws {
        let setup = "async function* inner() { item = new Fast(); yield 0; }"
        for (operand, expected) in [
            ("inner()", Set(["Fast"])), ("inner() || []", Set(["Fast"])), ("inner() ?? []", Set(["Fast"])),
            ("false && inner() || []", [])
        ] {
            let state = try widenedAdvance("async function* gen() { yield* (\(operand)); }", setup: setup)
            XCTAssertEqual(PR60Script.types(in: state.writes), expected, operand)
        }
    }

    func testOnlyAsyncWidenedYieldPublishesPromiseRejectionEffects() throws {
        let synchronous = try widenedAdvance("function* gen() { try { yield p; } catch { item = new Fast(); } }")
        let syncProgress = try iteratorProgress(in: synchronous)
        guard case .uncertain = syncProgress else {
            return XCTFail("Expected an uncertain synchronous iterator position")
        }
        XCTAssertTrue(syncProgress.deferred.isEmpty)
        XCTAssertTrue(PR60Script.types(in: synchronous.writes).isEmpty)

        let asynchronous = try widenedAdvance("async function* gen() { try { yield p; } catch { item = new Fast(); } }")
        let asyncProgress = try iteratorProgress(in: asynchronous)
        guard case let .pending(pending) = asyncProgress else {
            return XCTFail("Expected a pending async advance")
        }
        XCTAssertEqual(PR60Script.types(in: asyncProgress.deferred), ["Fast"])
        XCTAssertFalse(pending.mayHaveSettled)
    }

    private func widenedAdvance(_ generator: String, setup: String = "") throws -> ScriptInvocationEffects.State {
        let (body, flow) = try PR60Script.fixture("""
        function run(p) {
            let item = new Slow();
            \(setup)
            \(generator)
            const it = gen();
            void it.next();
        }
        """)
        let (call, receiver) = try PR60Script.iteratorCall("it.next()", in: body, flow: flow)
        var replay = ScriptInvocationEffects(flow: flow, node: call, visitLimit: 1, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        replay.widenIterators(receiver, at: call.id, awaited: false, state: &state)
        return state
    }

    private func iteratorProgress(in state: ScriptInvocationEffects.State) throws -> ScriptIteratorFact.Progress {
        let found = state.values.values.compactMap { value -> ScriptIteratorFact.Progress? in
            guard case let .progress(progress) = value.iterator else { return nil }
            return progress
        }
        XCTAssertEqual(found.count, 1)
        return try XCTUnwrap(found.first)
    }
}
