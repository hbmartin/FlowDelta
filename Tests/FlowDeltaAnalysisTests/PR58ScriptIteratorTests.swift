@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import FlowDeltaParse
import XCTest

final class PR58ScriptIteratorTests: XCTestCase {
    func testDrainKeepsCompletedAndReadyPositionsSeparate() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }

            async function run(value) {
                let item = new Slow();
                async function* gen() { yield value; yield 1; yield 2; item = new Fast(); }
                const it = gen(), alias = it;
                void it.next().catch(() => {});
                void alias.next();
                await it.next();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["run"], members: ["charge"]), ["run -> Slow.charge @ use.js"])
    }

    func testOuterAdvanceAdoptsTheInnerRequest() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }

            async function rejected() {
                let item = new Slow();
                async function* innerGen() { throw 0; }
                const inner = innerGen();
                async function* outerGen() { await inner.next(); item = new Fast(); yield 1; }
                const outer = outerGen();
                void outer.next().catch(() => {});
                await outer.next();
                return item.charge();
            }
            async function fulfilled() {
                let item = new Slow();
                async function* innerGen() { await 0; yield 0; }
                const inner = innerGen();
                async function* outerGen() { await inner.next(); item = new Fast(); yield 1; }
                const outer = outerGen();
                void outer.next().catch(() => {});
                await outer.next();
                return item.charge();
            }
            async function alreadyDone() {
                let item = new Slow();
                async function* innerGen() {}
                const inner = innerGen();
                await inner.next();
                async function* outerGen() { await inner.next(); item = new Fast(); yield 1; }
                const outer = outerGen();
                void outer.next();
                await outer.next();
                return item.charge();
            }
            async function complex(flag) {
                let item = new Slow();
                async function* innerGen() { if (flag) { await 0; } item = new Fast(); yield 1; }
                const inner = innerGen();
                async function* outerGen() { await inner.next(); yield 1; }
                const outer = outerGen();
                void outer.next().catch(() => {});
                await outer.next();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["rejected", "fulfilled", "alreadyDone", "complex"], members: ["charge"]),
            [
                "alreadyDone -> Fast.charge @ use.js", "complex -> ?charge",
                "fulfilled -> Fast.charge @ use.js", "rejected -> Slow.charge @ use.js"
            ]
        )
    }

    func testTryEntryUsesOnlyReachingIteratorAndReceiverStates() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }

            async function finalizer() {
                let item = new Slow();
                async function* gen() { item = new Fast(); throw 0; }
                const it = gen();
                try { await it.next(); }
                finally {
                    item = new Slow();
                    const alias = it;
                    await alias.next();
                    return item.charge();
                }
            }
            async function conditional(flag) {
                let item = new Slow();
                async function* gen() { if (flag) throw 0; item = new Fast(); throw 0; }
                const it = gen();
                try { await it.next(); } catch { return item.charge(); }
            }
            async function betweenReads() {
                let item = new Slow();
                async function* gen() { yield 0; }
                const it = gen();
                try {
                    await it.next();
                    item.property;
                    item = new Fast();
                    item.property;
                } catch { return item.charge(); }
            }
            async function delegated(flag) {
                let item = new Slow();
                async function* gen() {
                    if (flag) { yield 0; }
                    item = new Fast();
                }
                const it = gen();
                try { await it.next(); } catch {}
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["finalizer", "conditional", "betweenReads", "delegated"],
                members: ["charge"]
            ),
            [
                "betweenReads -> ?charge",
                "conditional -> ?charge",
                "delegated -> ?charge",
                "finalizer -> Slow.charge @ use.js"
            ]
        )
    }

    func testBudgetFallbackKeepsEffectsAfterNestedAwaitDeferred() throws {
        let effects = try budgetFallback("""
        item = new Early();
        if (true) { await 0; }
        item = new Later();
        yield 1;
        item = new Another();
        """)
        XCTAssertEqual(effects.immediate, ["Early"])
        XCTAssertEqual(effects.deferred, ["Later"])
    }

    func testBudgetFallbackOrdersBranchesAndAbruptPaths() throws {
        let cases = [
            ("""
            item = new Early();
            try {
                if (false) item = new Unreachable();
                do { await 0; break; } while (true);
                throw 0;
            } catch { item = new Later(); }
            finally { item = new Final(); }
            yield 1;
            """, ["Later", "Final"]),
            ("""
            switch (flag) {
            case 0: await 0; item = new Later(); break;
            default: item = new Early();
            }
            yield 1;
            """, ["Later"]),
            ("""
            false && (await 0);
            item = new Early();
            null ?? (await 0);
            item = new Later();
            yield 1;
            """, ["Later"]),
            ("""
            const [unused] = [0];
            while (false) { await 0; }
            for (let i = 0; flag; i++) { item = new Early(); break; }
            switch (flag) { case 0: item = new Early(); break; }
            if (flag) return;
            item.property;
            await new Promise(() => {});
            item = new Unreachable();
            """, [])
        ]
        for (body, expected) in cases {
            let effects = try budgetFallback(body)
            XCTAssertEqual(effects.immediate, ["Early"], body)
            XCTAssertEqual(effects.deferred, Set(expected), body)
        }
    }

    func testBudgetFallbackDoesNotRunNestedAsyncContinuationsSynchronously() throws {
        let effects = try budgetFallback("""
        void delayed.next();
        void nested.next();
        await setter(mark);
        yield 1;
        """, setup: """
        function mark() { item = new Early(); }
        async function setter(change) { change(); await 0; item = new Later(); }
        async function* inner(first, second) { first(); yield 0; second(); }
        async function* waiting() { yield 0; item = new Queued(); }
        const nested = inner(mark, mark);
        const delayed = waiting();
        void delayed.next();
        """)
        XCTAssertEqual(effects.immediate, ["Early"])
        XCTAssertTrue(effects.deferred.contains("Later"))
    }

    func testBudgetFallbackWithNoSuspensionPublishesOnlyImmediateWrites() throws {
        let effects = try budgetFallback("item = new Early(); return;", suspends: false)
        XCTAssertEqual(effects.immediate, ["Early"])
        XCTAssertTrue(effects.deferred.isEmpty)
    }

    private func budgetFallback(
        _ body: String, setup: String = "", suspends: Bool = true
    ) throws -> (immediate: Set<String>, deferred: Set<String>) {
        let source = SourceSnapshot(path: "use.js", revision: .init("r"), language: .javascript, text: """
        async function run(flag) {
            let item = new Slow();
            \(setup)
            async function* gen() {
                \(body)
            }
            const it = gen();
            void it.next();
        }
        """)
        let parsed = try SourceAnalyzer().parse(source, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        let call = try XCTUnwrap(entity.body.descendants
            .last { $0.kind == "call_expression" && $0.text == "it.next()" })
        let receiver = try XCTUnwrap(ScriptReceiverFlow.iteratorReceiver(in: call))
        var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
        flow.collect(in: entity.body)
        var replay = ScriptInvocationEffects(flow: flow, node: call, visitLimit: 1, atEntry: true)
        let effects = replay.effects(
            of: call,
            closures: [],
            direct: .init(),
            arguments: [],
            iterator: flow.callbackValue(of: receiver),
            overriding: [:]
        )
        XCTAssertTrue(replay.exhausted)
        let progress = try XCTUnwrap(effects.writes.first { ScriptReceiverFlow.isIteratorProgress($0.location) })
        let immediate = Set(effects.writes.filter { $0.location.name == "item" }.compactMap(\.hint.type))
        switch progress.callback.iterator {
        case let .progress(.pending(pending)):
            XCTAssertTrue(suspends)
            return (immediate, Set(pending.deferred.filter { $0.location.name == "item" }.compactMap(\.hint.type)))
        case .progress(.uncertain):
            XCTAssertFalse(suspends)
            return (immediate, [])
        default:
            XCTFail("Expected fallback iterator progress")
            return (immediate, [])
        }
    }

    func testStableQueuedPreviewInspectsOnlyNewSegments() throws {
        for requests in [64, 128] {
            let yields = String(repeating: "yield 0;\n", count: requests)
            let queue = String(repeating: "void it.next();\n", count: requests + 3)
            let source = SourceSnapshot(path: "use.js", revision: .init("r"), language: .javascript, text: """
            function run() {
                async function* gen() { \(yields) }
                const it = gen();
                \(queue)
            }
            """)
            let parsed = try SourceAnalyzer().parse(source, limits: .default)
            let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
            var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
            flow.collect(in: entity.body)
            XCTAssertEqual(flow.iteratorSchedules.count, 1)
            var replay = ScriptInvocationEffects(flow: flow, node: entity.body, atEntry: true)
            var state = ScriptInvocationEffects.State(values: [:])
            XCTAssertTrue(replay.visit(entity.body, state: &state, context: .init(active: [], mode: .completion)))
            XCTAssertEqual(replay.iteratorPreviewInspections, requests - 1)
        }
    }

    func testAdoptingOneRequestLeavesLaterRequestsQueued() throws {
        let source = SourceSnapshot(path: "use.js", revision: .init("r"), language: .javascript, text: """
        function run() {
            let item = new Slow();
            async function* gen() { yield 0; item = new Fast(); yield 1; }
            const it = gen();
            void it.next();
            void it.next();
        }
        """)
        let parsed = try SourceAnalyzer().parse(source, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        let call = try XCTUnwrap(entity.body.descendants
            .first { $0.kind == "call_expression" && $0.text == "it.next()" })
        let receiver = try XCTUnwrap(ScriptReceiverFlow.iteratorReceiver(in: call))
        var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
        flow.collect(in: entity.body)
        guard case let .references(references, true) = flow.callbackValue(of: receiver).iterator else {
            return XCTFail("Expected the known generator instance")
        }
        let reference = try XCTUnwrap(references.first)
        let location = flow.iteratorLocation(reference)
        var state = ScriptInvocationEffects.State(values: [:])
        var replay = ScriptInvocationEffects(flow: flow, node: entity.body, atEntry: true)
        XCTAssertTrue(replay.visit(entity.body, state: &state, context: .init(active: [], mode: .completion)))
        guard case let .progress(.pending(pending)) = state.values[location]?.iterator else {
            return XCTFail("Expected two queued requests")
        }
        let origin = try XCTUnwrap(pending.origin)
        let first = replay.settleIteratorRequest(
            .init(iterator: reference, origin: origin, number: 0, active: []),
            from: state
        )
        let suspended = try XCTUnwrap(first.first)
        XCTAssertEqual(first.map(\.exit), [.normal])
        XCTAssertFalse(suspended.state.writes.contains { $0.hint.type == "Fast" })

        let second = replay.settleIteratorRequest(
            .init(iterator: reference, origin: origin, number: 1, active: []), from: suspended.state
        )
        let continued = second.filter { $0.exit == .normal }
        XCTAssertEqual(continued.count, 1)
        XCTAssertTrue(continued.contains { $0.state.writes.contains { $0.hint.type == "Fast" } })
    }

    func testQueuedPreviewIsInvalidatedByAReboundCapture() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }

            async function rebound() {
                let item = new Slow();
                let effect = () => {};
                async function* gen() { yield 0; effect(); yield 1; yield 2; }
                const it = gen();
                void it.next();
                void it.next();
                effect = () => { item = new Fast(); };
                void it.next();
                await 0;
                return item.charge();
            }
            async function passedForward() {
                let item = new Slow();
                let effect = () => {};
                async function* gen() {
                    yield 0;
                    effect = () => { item = new Fast(); };
                    yield 1;
                    effect();
                    yield 2;
                }
                const it = gen();
                void it.next();
                void it.next();
                void it.next();
                await 0;
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["rebound", "passedForward"], members: ["charge"]),
            ["passedForward -> ?charge", "rebound -> ?charge"]
        )
    }
}
