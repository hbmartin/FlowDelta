@testable import FlowDeltaCore
import XCTest

final class PR63IteratorCleanupTests: XCTestCase {
    func testBlockedActiveFinalizerKeepsCloseAndQueuedAdvancePending() throws {
        for observed in ["closed", "after"] {
            let result = try replay("""
            async function run() {
                let item = new Slow();
                async function* gen() {
                    try { yield 0; } finally { await new Promise(() => {}); item = new Unexpected(); }
                }
                const it = gen();
                await it.next();
                const closed = it.return(0);
                const after = it.next();
                await \(observed);
                item = new Fast();
            }
            """)
            XCTAssertFalse(result.continues)
            XCTAssertTrue(result.exits.contains(.blocked))
            XCTAssertFalse(result.types.contains("Fast"))
            XCTAssertFalse(result.types.contains("Unexpected"))
        }
    }

    func testConditionalFinalizerCanAlsoFinish() throws {
        let result = try replay("""
        async function run(flag) {
            let item = new Slow();
            async function* gen() {
                try { yield 0; } finally { if (flag) { await new Promise(() => {}); } }
            }
            const it = gen();
            await it.next();
            await it.return(0);
            item = new Fast();
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertTrue(result.exits.contains(.blocked))
        XCTAssertTrue(result.types.contains("Fast"))
    }

    func testHandledThrowRunsPostCatchCodeAndStopsAtNextYield() throws {
        let (body, flow) = try PR60Script.fixture("""
        function run() {
            let item = new Slow();
            function* gen() {
                try { yield 0; } catch {}
                item = new Fast();
                yield 1;
                item = new Later();
            }
            const it = gen();
            it.next();
            it.throw(0);
            it.next();
        }
        """)
        var invocation = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        let context = ScriptInvocationEffects.Context(active: [], mode: .completion)
        for statement in body.children where ScriptInvocationEffects.isOperand(statement) {
            XCTAssertTrue(invocation.visit(statement, state: &state, context: context))
            if statement.text == "it.throw(0);" {
                XCTAssertTrue(PR60Script.types(in: state.writes).contains("Fast"))
                XCTAssertFalse(PR60Script.types(in: state.writes).contains("Later"))
            }
        }
        XCTAssertTrue(PR60Script.types(in: state.writes).contains("Later"))
    }

    func testOnlyIdleThrowRunsItsPrefixBeforeCallerAwaits() throws {
        for (firstAdvance, isIdle) in [("await it.next();", true), ("const first = it.next();", false)] {
            let result = try replay("""
            async function run() {
                let item = new Slow();
                async function* gen() {
                    void 0;
                    try { yield 0; } finally { item = new Fast(); await 0; item = new Later(); }
                }
                const it = gen();
                \(firstAdvance)
                const thrown = it.throw(0);
            }
            """)
            XCTAssertTrue(result.continues)
            XCTAssertEqual(result.types.contains("Fast"), isIdle)
            XCTAssertFalse(result.types.contains("Later"))
            if isIdle {
                XCTAssertTrue(result.delayedTypes.contains("Later"))
                XCTAssertFalse(result.delayedTypes.contains("Fast"))
            }
        }
    }

    func testIdleThrowResumesFinalizerAndRejectsWithOriginalThrow() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function* gen() {
                try { yield 0; } finally { item = new Fast(); await 0; item = new Later(); }
            }
            const it = gen();
            await it.next();
            const thrown = it.throw(0);
            try { await thrown; item = new Unexpected(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertTrue(result.types.isSuperset(of: ["Fast", "Later", "Caught"]))
        XCTAssertFalse(result.types.contains("Unexpected"))
    }

    func testNestedCleanupTransfersGrowWithSyntax() throws {
        let small = try nestedTransfers(depth: 16)
        let medium = try nestedTransfers(depth: 32)
        let large = try nestedTransfers(depth: 64)
        XCTAssertGreaterThan(small, 0)
        XCTAssertGreaterThan(medium, small)
        XCTAssertGreaterThan(large, medium)
        XCTAssertLessThanOrEqual(large, small * 5)
    }

    func testCleanupSummaryTracksIsolatedRegionsAndStopsAtBudget() throws {
        let (body, flow) = try PR60Script.fixture("""
        function run() {
            async function* gen() {
                try { yield 0; } finally {
                    if (false) {
                        try {} finally { throw 1; }
                    }
                }
            }
        }
        """)
        let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
        let source = try XCTUnwrap(generator.firstChild(fieldName: "body"))
        let cleanup = ScriptInvocationEffects.iteratorCleanup(in: source, throwing: false)
        let complete = ScriptIteratorPrefix(
            flow: flow,
            body: source,
            cleanup: cleanup,
            isAsync: true,
            maximumTransfers: 500
        )
        XCTAssertTrue(complete.mayThrow)
        let partial = ScriptIteratorPrefix(
            flow: flow,
            body: source,
            cleanup: cleanup,
            isAsync: true,
            maximumTransfers: 2
        )
        XCTAssertTrue(partial.exhausted)
        XCTAssertLessThanOrEqual(partial.visitedTransfers, 2)

        let reference = ScriptIteratorFact.Reference(creation: body.id, callable: generator.id)
        let location = flow.iteratorLocation(reference)
        let iterator = ScriptInvocationEffects.IteratorReplay(
            body: source, location: location, site: body.id, canReplayPrefix: false, isAsync: true
        )
        var replay = ScriptInvocationEffects(flow: flow, node: body, visitLimit: 2)
        let paths = replay.endIterator(
            iterator,
            progress: .uncertain(nil, []),
            throwing: false,
            from: .init(values: [:]),
            context: .init(active: [], mode: .completion)
        )
        XCTAssertTrue(replay.exhausted)
        XCTAssertTrue(paths.contains { $0.exit == .blocked })
        let normal = try XCTUnwrap(paths.first { $0.exit == .normal })
        guard case .uncertain = replay.iteratorProgress(at: location, state: normal.state) else {
            return XCTFail("Budget exhaustion cannot prove iterator completion")
        }
    }

    private func nestedTransfers(depth: Int) throws -> Int {
        let nested = (0 ..< depth).reduce("let x = 0;") { inside, _ in "try {} finally { \(inside) }" }
        let (body, flow) = try PR60Script.fixture("""
        function run() {
            function* gen() { try { yield 0; } finally { \(nested) } }
        }
        """)
        let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
        let source = try XCTUnwrap(generator.firstChild(fieldName: "body"))
        let cleanup = ScriptInvocationEffects.iteratorCleanup(in: source, throwing: false)
        return ScriptIteratorPrefix(
            flow: flow, body: source, cleanup: cleanup, isAsync: false, maximumTransfers: 50000
        ).visitedTransfers
    }

    private func replay(_ source: String) throws
        -> (continues: Bool, exits: [ScriptInvocationEffects.Exit], types: Set<String>, delayedTypes: Set<String>)
    {
        let (body, flow) = try PR60Script.fixture(source)
        var invocation = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        let checkpoint = invocation.stopCheckpoint()
        var state = ScriptInvocationEffects.State(values: [:])
        let continues = invocation.visit(
            body,
            state: &state,
            context: .init(active: [], mode: .completion, isAsync: true)
        )
        let exits = invocation.takeStops(from: checkpoint)
        let types = exits.reduce(into: PR60Script.types(in: state.writes)) {
            $0.formUnion(PR60Script.types(in: $1.state.writes))
        }
        let delayed = state.values.values.reduce(into: Set<String>()) { types, value in
            if case let .progress(progress) = value.iterator {
                types.formUnion(PR60Script.types(in: progress.deferred))
            }
        }
        return (continues, exits.map(\.exit), types, delayed)
    }
}
