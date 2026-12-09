@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import FlowDeltaParse
import XCTest

final class PR59ScriptIteratorTests: XCTestCase {
    func testWrappedRequestFulfillsWhenGeneratorReturns() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function wrapped() {
                let item = new Slow();
                async function* gen() { await 0; return 1; }
                async function wrapper() {
                    const it = gen();
                    await (it.next() || null);
                    item = new Fast();
                }
                await wrapper();
                return item.charge();
            }
            async function direct() {
                let item = new Slow();
                async function* gen() { await 0; return 1; }
                async function wrapper() {
                    const it = gen();
                    await it.next();
                    item = new Fast();
                }
                await wrapper();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["wrapped", "direct"], members: ["charge"]),
            ["direct -> Fast.charge @ use.js", "wrapped -> Fast.charge @ use.js"]
        )
    }

    func testSeparatelyAdoptedRequestsKeepTerminalOutcomeAndOrigin() throws {
        let cases: [(String, ScriptInvocationEffects.Exit)] = [
            ("return 1;", .normal), ("return finish();", .normal), ("throw 1;", .thrown), ("while (true) {}", .blocked)
        ]
        for (ending, expected) in cases {
            let (body, flow) = try fixture("""
            function run() {
                async function finish() { await 0; return 1; }
                async function* gen() { await 0; \(ending) }
                const it = gen();
                void it.next();
                void it.next();
            }
            """)
            let (_, callback) = try iteratorCall("it.next()", in: body, flow: flow)
            guard case let .references(references, true) = callback.iterator else {
                return XCTFail("Missing known iterator instance")
            }
            let reference = try XCTUnwrap(references.first)
            let location = flow.iteratorLocation(reference)
            var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
            var state = ScriptInvocationEffects.State(values: [:])
            XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [], mode: .completion)))
            guard case let .progress(.pending(pending)) = state.values[location]?.iterator else {
                return XCTFail("Expected two requests")
            }
            let origin = try XCTUnwrap(pending.origin)
            let first = replay.settleIteratorRequest(
                .init(iterator: reference, origin: origin, number: 0, active: []), from: state
            )
            XCTAssertEqual(first.map(\.exit), [expected])
            let settled = try XCTUnwrap(first.first).state
            func exits(
                _ number: Int,
                origin: StableID,
                iterator: ScriptIteratorFact.Reference
            ) -> [ScriptInvocationEffects.Exit] {
                replay.settleIteratorRequest(
                    .init(iterator: iterator, origin: origin, number: number, active: []), from: settled
                ).map(\.exit)
            }
            XCTAssertEqual(exits(0, origin: origin, iterator: reference), [expected])
            let later: ScriptInvocationEffects.Exit = expected == .blocked ? .blocked : .normal
            XCTAssertEqual(exits(1, origin: origin, iterator: reference), [later])
            XCTAssertEqual(exits(2, origin: origin, iterator: reference), [.normal, .thrown])
            XCTAssertEqual(exits(1, origin: body.id, iterator: reference), [.normal, .thrown])
            let unrelated = ScriptIteratorFact.Reference(creation: body.id, callable: reference.callable)
            XCTAssertEqual(exits(1, origin: origin, iterator: unrelated), [.normal, .thrown])
        }
    }

    func testTwoOuterGeneratorsAdoptSeparateRequestsOfACompletedIterator() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function run() {
                let item = new Slow();
                async function* innerGen() { await 0; }
                const inner = innerGen();
                async function* first() { await inner.next(); yield 1; }
                async function* second() { await inner.next(); item = new Fast(); yield 1; }
                const a = first(), b = second();
                void a.next();
                void b.next();
                await a.next();
                await b.next();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["run"], members: ["charge"]), ["run -> Fast.charge @ use.js"])
    }

    func testPendingAdvanceCannotHideReadyAdvanceOfSameGenerator() throws {
        let (body, flow) = try fixture("""
        function run() {
            let item = new Slow();
            async function* gen() { item = new Fast(); await 0; yield 1; }
            const a = gen(), b = gen();
            void a.next();
            item = new Slow();
            void a.next();
            void b.next();
        }
        """)
        let (pending, _) = try iteratorCall("a.next()", in: body, flow: flow)
        let (ready, _) = try iteratorCall("b.next()", in: body, flow: flow)
        let offset = pending.range.start.utf16Offset
        for calls in [[pending, ready], [ready, pending], [pending]] {
            var widening = ScriptInvocationWidening(flow: flow, offset: offset, captureOffset: offset, values: [:])
            widening.synchronousOnly = true
            widening.visit(calls, operationsOnly: true)
            XCTAssertEqual(types(in: widening.writes), calls.count == 1 ? [] : ["Fast"])
        }
    }

    func testFallbackRoutesContinueThroughConditionAndFinalizer() throws {
        let continued = try fallback("""
        outer: do {
            try { switch (flag) { default: continue outer; } }
            finally { item = new Cleanup(); }
        } while (await false);
        item = new Fast();
        yield 1;
        """)
        XCTAssertEqual(continued.immediate, ["Cleanup"])
        XCTAssertEqual(continued.deferred, ["Fast"])

        let broken = try fallback("do { break; } while (await false); item = new Fast(); yield 1;")
        XCTAssertEqual(broken.immediate, ["Fast"])
        XCTAssertTrue(broken.deferred.isEmpty)

        let incremented = try fallback("for (; flag; await 0) { continue; } item = new Fast(); yield 1;")
        XCTAssertEqual(incremented.immediate, ["Fast"])
        XCTAssertEqual(incremented.deferred, ["Fast"])
    }

    func testFallbackSeparatesSwitchSelectionFromBodyFallthrough() throws {
        let unmatched = try fallback("""
        switch (1) { default: item = new Fast(); break; case await 0: break; }
        yield 1;
        """)
        XCTAssertTrue(unmatched.immediate.isEmpty)
        XCTAssertEqual(unmatched.deferred, ["Fast"])

        let matched = try fallback("""
        switch (1) { case 1: default: case await 0: item = new Fast(); break; }
        yield 1;
        """)
        XCTAssertEqual(matched.immediate, ["Fast"])
        XCTAssertTrue(matched.deferred.isEmpty)
    }

    func testFallbackFollowsOnlyReachableAdoptionAndDoesNotRepeatImmediateWrite() throws {
        let setup = "async function setter() { item = new Early(); await 0; item = new Fast(); }"
        for operand in ["false && setter()", "true || setter()", "false ? setter() : 0"] {
            let skipped = try fallback("yield (\(operand));", setup: setup)
            XCTAssertTrue(skipped.immediate.isEmpty, operand)
            XCTAssertTrue(skipped.deferred.isEmpty, operand)
            XCTAssertTrue(skipped.detached.isEmpty, operand)
        }
        for operand in [
            "true && setter()",
            "null ?? setter()",
            "(0, setter())",
            "setter() || null",
            "flag ? setter() : 0"
        ] {
            let taken = try fallback("yield (\(operand));", setup: setup)
            XCTAssertEqual(taken.immediate, ["Early"], operand)
            XCTAssertEqual(taken.deferred, ["Fast"], operand)
        }
    }

    func testDetachedFallbackOutlivesIteratorCompletion() throws {
        let setup = "async function setter() { await 0; item = new Fast(); }"
        for body in ["void setter(); yield 1;", "void setter(); return;"] {
            let effects = try fallback(body, setup: setup)
            XCTAssertTrue(effects.immediate.isEmpty)
            XCTAssertTrue(effects.deferred.isEmpty)
            XCTAssertEqual(effects.detached, ["Fast"])
        }

        let separate = try fallback(
            "void setter(); yield value();",
            setup: setup + " function value() { return 1; }"
        )
        XCTAssertTrue(separate.deferred.isEmpty)
        XCTAssertEqual(separate.detached, ["Fast"])

        let padding = String(repeating: "void 0; ", count: 16700)
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() {} }
            class Fast { charge() {} }
            async function run() {
                let item = new Slow();
                \(setup)
                async function* gen() { \(padding) void setter(); return; }
                const it = gen();
                void it.next();
                item.charge();
                await 0;
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["charge"]),
            ["run -> ?charge", "run -> Slow.charge @ use.js"]
        )
    }

    private func fallback(
        _ source: String, setup: String = ""
    ) throws -> (immediate: Set<String>, deferred: Set<String>, detached: Set<String>) {
        let (body, flow) = try fixture("""
        function run(flag) {
            let item = new Slow();
            \(setup)
            async function* gen() { \(source) }
            const it = gen();
            void it.next();
        }
        """)
        let (call, callback) = try iteratorCall("it.next()", in: body, flow: flow)
        var replay = ScriptInvocationEffects(flow: flow, node: call, visitLimit: 1, atEntry: true)
        let effects = replay.effects(
            of: call, closures: [], direct: .init(), arguments: [], iterator: callback, overriding: [:]
        )
        XCTAssertTrue(replay.exhausted)
        let update = try XCTUnwrap(effects.writes.first { ScriptReceiverFlow.isIteratorProgress($0.location) })
        guard case let .progress(progress) = update.callback.iterator else {
            XCTFail("Expected iterator progress")
            return ([], [], [])
        }
        return (types(in: effects.writes), types(in: progress.deferred), types(in: effects.detached))
    }

    private func types(in writes: some Sequence<ScriptReceiverFlow.Mutation>) -> Set<String> {
        Set(writes.filter { $0.location.name == "item" }.compactMap(\.hint.type))
    }

    private func fixture(_ source: String) throws -> (SyntaxNode, ScriptReceiverFlow) {
        let snapshot = SourceSnapshot(path: "use.js", revision: .init("r"), language: .javascript, text: source)
        let parsed = try SourceAnalyzer().parse(snapshot, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
        flow.collect(in: entity.body)
        return (entity.body, flow)
    }

    private func iteratorCall(
        _ text: String, in body: SyntaxNode, flow: ScriptReceiverFlow
    ) throws -> (SyntaxNode, ScriptCallbackValue) {
        let call = try XCTUnwrap(body.descendants.last { $0.kind == "call_expression" && $0.text == text })
        let receiver = try XCTUnwrap(ScriptReceiverFlow.iteratorReceiver(in: call))
        return (call, flow.callbackValue(of: receiver))
    }
}
