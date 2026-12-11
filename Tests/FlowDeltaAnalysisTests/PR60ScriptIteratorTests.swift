@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import FlowDeltaParse
import XCTest

final class PR60ScriptIteratorTests: XCTestCase {
    private let prelude = PR60Script.prelude

    // MARK: - C2

    func testSuspensionResumesAtTheTopLevelStatementContainingIt() throws {
        // The loop may also finish, so the request joins with a completed path. Its frame still resumes at the loop.
        let looped = try PR60Script.advance("for (const x of xs) { item = new Fast(); yield x; } item = new Late();")
        XCTAssertEqual(looped.progress?.frame?.statement, 0)

        // The await suspends at statement 1 even though the other branch reaches the yield at statement 2.
        let nested = try PR60Script.advance("item = new Early(); if (flag) { await 0; } yield 0; item = new Late();")
        XCTAssertEqual(nested.progress?.frame?.statement, 1)

        let yielded = try PR60Script.advance("item = new Early(); yield 0; item = new Late();")
        XCTAssertEqual(yielded.progress?.frame?.statement, 2)
    }

    func testExhaustedAwaitedAdvancePublishesUncertainProgress() throws {
        let advanced = try PR60Script.advance("yield 0; item = new Fast(); yield 1;", awaited: true, visitLimit: 1)
        guard case .uncertain? = advanced.progress else {
            return XCTFail("Expected uncertain progress, got \(String(describing: advanced.progress))")
        }
        XCTAssertEqual(advanced.writes, ["Fast"])
    }

    func testUndrainableRequestPublishesUncertainProgress() throws {
        let (body, flow) = try PR60Script.fixture("""
        function run() {
            let item = new Slow();
            async function* gen() { await 0; item = new Fast(); yield 1; }
            const it = gen();
            void it.next();
        }
        """)
        let (_, callback) = try PR60Script.iteratorCall("it.next()", in: body, flow: flow)
        guard case let .references(references, true) = callback.iterator else {
            return XCTFail("Missing known iterator instance")
        }
        let reference = try XCTUnwrap(references.first)
        let location = flow.iteratorLocation(reference)
        var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [], mode: .completion)))
        guard case let .progress(.pending(pending)) = state.values[location]?.iterator else {
            return XCTFail("Expected a request")
        }
        let origin = try XCTUnwrap(pending.origin)
        // The settling replay is already at its depth limit, so the request cannot drain precisely.
        let active = Set((0 ..< 16).map { StableID(rawValue: "depth\($0)") })
        let paths = replay.settleIteratorRequest(
            .init(iterator: reference, origin: origin, number: 0, active: active), from: state
        )
        XCTAssertFalse(paths.isEmpty)
        for path in paths {
            guard case .progress(.uncertain) = path.state.values[location]?.iterator else {
                return XCTFail("Expected uncertain progress after \(path.exit)")
            }
        }
    }

    func testAdvanceBeyondTheReplayDepthAppliesItsSynchronousPrefix() throws {
        func chain(_ name: String, generator: String) -> String {
            let helpers = (0 ..< 15).map { "function f\($0)() { f\($0 + 1)(); }" }.joined(separator: "\n")
            return """
            async function \(name)() {
                let item = new Slow();
                \(generator)
                const it = gen();
                \(helpers)
                function f15() { void it.next(); }
                f0();
                return item.charge();
            }
            """
        }
        let source = [
            prelude,
            chain("prefix", generator: "async function* gen() { item = new Fast(); yield 0; }"),
            chain("suffix", generator: "async function* gen() { yield 0; item = new Fast(); }")
        ].joined(separator: "\n")
        let report = try analyzeMembers([("use.js", .javascript, "", source)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["prefix", "suffix"], members: ["charge"]),
            ["prefix -> ?charge", "suffix -> Slow.charge @ use.js"]
        )
    }

    // MARK: - C3

    func testTryUpdatesDoNotDependOnTheTryBlockText() throws {
        func fixture(_ name: String, body: String) -> String {
            """
            async function \(name)(risky) {
                let item = new Slow();
                async function* gen() { item = new Fast(); yield 0; }
                const it = gen();
                function step() { it.next(); }
                try { \(body) } catch { return item.charge(); }
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                prelude,
                fixture("inline", body: "it.next(); risky();"),
                fixture("helper", body: "step(); risky();")
            ].joined(separator: "\n"))
        ])
        // The advance runs the generator's synchronous prefix before `risky()` can throw.
        XCTAssertEqual(
            try pr53Edges(report, callers: ["inline", "helper"], members: ["charge"]),
            ["helper -> Fast.charge @ use.js", "inline -> Fast.charge @ use.js"]
        )
    }

    func testThrowingPathsDoNotBlurTheNormalIteratorPosition() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            async function run() {
                let item = new Slow();
                async function* gen() { item.tag = 1; yield 0; yield 1; item = new Fast(); }
                const it = gen();
                await it.next();
                await it.next();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["run"], members: ["charge"]), ["run -> Slow.charge @ use.js"])
    }

    // MARK: - C4

    func testForAwaitSuspendsBeforeItsBodyInTheFallbackPrefix() throws {
        let looped = try PR60Script.fallback("for await (const x of flag) { item = new Fast(); } yield 1;")
        XCTAssertEqual(looped.immediate, [])
        XCTAssertEqual(looped.deferred, ["Fast"])

        let detached = try PR60Script.fallback(
            "void setter(); yield 1;",
            setup: "async function setter() { for await (const x of flag) item = new Fast(); }"
        )
        XCTAssertEqual(detached.immediate, [])
        XCTAssertEqual(detached.detached, ["Fast"])

        let synchronous = try PR60Script.fallback("for (const x of flag) { item = new Fast(); } yield 1;")
        XCTAssertEqual(synchronous.immediate, ["Fast"])
    }

    func testForAwaitBodyRunsAfterTheCallerContinues() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            async function called(src) {
                let item = new Slow();
                async function setter() { for await (const x of src) item = new Fast(); }
                setter();
                item = new Slow();
                await 0;
                return item.charge();
            }
            async function advanced(src) {
                let item = new Slow();
                async function* gen() { for await (const x of src) { item = new Fast(); } yield 1; }
                const it = gen();
                void it.next();
                item = new Slow();
                await 0;
                return item.charge();
            }
            async function synchronous(src) {
                let item = new Slow();
                async function setter() { for (const x of src) item = new Fast(); }
                setter();
                item = new Slow();
                await 0;
                return item.charge();
            }
            async function caller(src) {
                let item = new Slow();
                async function setter() { await 0; item = new Fast(); }
                setter();
                item = new Slow();
                for await (const x of src) {}
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["called", "advanced", "synchronous", "caller"], members: ["charge"]),
            [
                "advanced -> ?charge",
                "called -> ?charge",
                "caller -> ?charge",
                "synchronous -> Slow.charge @ use.js"
            ]
        )
    }

    func testRejectedYieldOperandReachesTheFallbackCatch() throws {
        let rejected = try PR60Script.fallback("try { yield flag; } catch { item = new Fast(); } yield 1;")
        XCTAssertEqual(rejected.deferred, ["Fast"])

        let literal = try PR60Script.fallback("try { yield 0; } catch { item = new Fast(); } yield 1;")
        XCTAssertEqual(literal.deferred, [])
    }

    func testDelegatedYieldRunsTheInnerGeneratorPrefix() throws {
        let delegated = try PR60Script.fallback(
            "yield* inner(); yield 1;",
            setup: "async function* inner() { item = new Fast(); await 0; item = new Late(); yield 0; }"
        )
        XCTAssertEqual(delegated.immediate, ["Fast"])
        XCTAssertTrue(delegated.deferred.contains("Late"), "\(delegated.deferred)")

        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            async function run() {
                let item = new Slow();
                async function* inner() { item = new Fast(); yield 0; }
                async function* outer() { yield* inner(); }
                const it = outer();
                await it.next();
                return item.charge();
            }
            """)
        ])
        let edges = try pr53Edges(report, callers: ["run"], members: ["charge"])
        XCTAssertTrue(edges == ["run -> Fast.charge @ use.js"] || edges == ["run -> ?charge"], "\(edges)")
    }

    // MARK: - C5

    func testRequestThatMayHaveSettledLetsTheNextAdvanceRunItsPrefix() throws {
        func fixture(_ name: String, waits: String) -> String {
            """
            async function \(name)() {
                let item = new Slow();
                async function* gen() { await 0; yield 0; item = new Fast(); yield 1; }
                const it = gen();
                void it.next();
                \(waits)
                item = new Slow();
                void it.next();
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                prelude,
                fixture("waited", waits: "await 0; await 0;"),
                fixture("queued", waits: ""),
                """
                async function nested() {
                    let item = new Slow();
                    async function* gen() { await 0; yield 0; item = new Fast(); yield 1; }
                    const it = gen();
                    async function step() { await 0; await 0; item = new Slow(); void it.next(); }
                    void it.next();
                    await step();
                    return item.charge();
                }
                """
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["waited", "queued", "nested"], members: ["charge"]),
            ["nested -> ?charge", "queued -> Slow.charge @ use.js", "waited -> ?charge"]
        )
    }

    // MARK: - C6

    func testPreviewJournalsStayBoundedAroundALivePreview() {
        typealias Location = ScriptReceiverFlow.Location
        let store = ScriptIteratorPreviews()
        let watched = Location(name: "watched", scope: 0 ..< 100)
        let other = Location(name: "other", scope: 0 ..< 100)
        let frame = ScriptIteratorFact.Frame(statement: 0, scope: 0 ..< 100, state: .init(values: [:]))
        func start(_ pending: ScriptIteratorFact.Pending, replay: Int) -> ScriptIteratorPreviews.Cursor? {
            let started = store.start(
                pending, scheduled: true, at: 20, through: 22, sourceRevision: 0, replayRevision: replay
            )
            started.preview.replayReads.insert(watched)
            return started.reused ? started.cursor : nil
        }
        let seed = store.replayChanged(other, after: 0)
        func create() -> ScriptIteratorFact.Pending {
            var pending = ScriptIteratorFact.Pending(frame: frame, site: nil)
            let started = store.start(
                pending, scheduled: true, at: 20, through: 22, sourceRevision: 0, replayRevision: seed
            )
            started.preview.replayReads.insert(watched)
            pending.preview = started.cursor
            return pending
        }
        var live = create()
        let idle = create()
        var revision = seed
        var reuses = 0
        for step in 1 ... 20000 {
            revision = store.replayChanged(other, after: revision)
            if step.isMultiple(of: 64), let cursor = start(live, replay: revision) {
                live.preview = cursor
                reuses += 1
            }
        }
        XCTAssertEqual(reuses, 20000 / 64)
        XCTAssertLessThanOrEqual(store.retainedChanges, 2 * 4096)
        // The idle preview started before the retained changes, so it cannot prove that nothing it read changed.
        XCTAssertNil(start(idle, replay: revision))
        XCTAssertNotNil(start(live, replay: revision))
    }

    // MARK: - R6-2

    func testUncertainPositionMayResumeAfterALaterYield() throws {
        func fixture(_ name: String, first: String) -> String {
            """
            async function \(name)(flag) {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); yield 1; }
                const it = gen();
                \(first)
                item = new Slow();
                void it.next();
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                prelude,
                fixture("maybe", first: "if (flag) await it.next();"),
                fixture("fresh", first: "")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["maybe", "fresh"], members: ["charge"]),
            ["fresh -> Slow.charge @ use.js", "maybe -> ?charge"]
        )
    }

    func testUncertainAdvancesWidenEachResumePointOnce() throws {
        for count in [8, 16, 32] {
            let locals = (0 ..< count).map { "let item\($0) = new Slow();" }.joined(separator: "\n")
            let segments = (0 ..< count).map { "item\($0) = new Fast(); yield \($0);" }.joined(separator: "\n")
            let calls = String(repeating: "if (flag) await it.next();\nvoid it.next();\n", count: count)
            let (_, flow) = try PR60Script.fixture("""
            async function run(flag) {
                \(locals)
                async function* gen() { \(segments) }
                const it = gen();
                \(calls)
            }
            """)
            let points = flow.iteratorPreviews.statistics.resumePoints
            XCTAssertGreaterThan(points, 0)
            // Each of the `count` uncertain advances widens at most one prefix per later yield.
            XCTAssertLessThanOrEqual(points, count * count, "\(count)")
        }
    }

    func testConditionalYieldResumeTraversalGrowsWithTheGeneratorBody() throws {
        func transfers(yields: Int) throws -> Int {
            let segments = (0 ..< yields).map { "if (flag) { yield \($0); item = new Fast(); }" }
                .joined(separator: "\n")
            let (body, flow) = try PR60Script.fixture("""
            async function run(flag) {
                let item = new Slow();
                async function* gen() { \(segments) }
            }
            """)
            let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
            let generatorBody = try XCTUnwrap(generator.firstChild(fieldName: "body"))
            let reference = ScriptIteratorFact.Reference(creation: body.id, callable: generator.id)
            var invocation = ScriptInvocationEffects(flow: flow, node: body)
            let replay = ScriptInvocationEffects.IteratorReplay(
                body: generatorBody,
                location: flow.iteratorLocation(reference),
                site: body.id,
                canReplayPrefix: true,
                isAsync: true
            )
            _ = invocation.otherResumes(replay, progress: .uncertain(nil, []), covering: 0, from: .init(values: [:]))
            return flow.iteratorPreviews.statistics.resumeTransfers
        }
        let small = try transfers(yields: 24)
        XCTAssertGreaterThan(small, 0)
        XCTAssertLessThanOrEqual(try transfers(yields: 96), small * 5)
    }

    // MARK: - R5-1

    func testConsumingAnIteratorOutsideNextUpdatesItsPosition() throws {
        func fixture(_ name: String, consume: String, generator: String = "item = new Fast(); yield 0;") -> String {
            """
            async function \(name)(helper) {
                let item = new Slow();
                async function* gen() { \(generator) }
                const it = gen();
                \(consume)
                item = new Slow();
                await it.next();
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                prelude,
                fixture("looped", consume: "for await (const x of it) break;"),
                fixture("returned", consume: "await it.return();"),
                fixture(
                    "guarded",
                    consume: "await it.return();",
                    generator: "try { item = new Fast(); yield 0; } finally { yield 1; }"
                ),
                fixture("thrown", consume: "try { await it.throw('stop'); } catch {}"),
                fixture("escaped", consume: "helper(it);"),
                fixture("untouched", consume: "helper();")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["looped", "returned", "guarded", "thrown", "escaped", "untouched"],
                members: ["charge"]
            ),
            [
                "escaped -> ?charge",
                "guarded -> Slow.charge @ use.js",
                "looped -> ?charge",
                "returned -> Slow.charge @ use.js",
                "thrown -> Slow.charge @ use.js",
                "untouched -> Fast.charge @ use.js"
            ]
        )
    }

    // MARK: - R5-8

    func testIteratorReturnedFromAFactoryKeepsItsIdentity() throws {
        func fixture(_ name: String, factory: String, create: String) -> String {
            """
            async function \(name)() {
                let item = new Slow();
                async function* gen() { item = new Fast(); yield 0; }
                \(factory)
                const it = \(create);
                await it.next();
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                prelude,
                fixture("direct", factory: "", create: "gen()"),
                fixture("factory", factory: "function make() { return gen(); }", create: "make()"),
                fixture("asyncFactory", factory: "async function make() { return gen(); }", create: "await make()")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["direct", "factory", "asyncFactory"], members: ["charge"]),
            [
                "asyncFactory -> Fast.charge @ use.js",
                "direct -> Fast.charge @ use.js",
                "factory -> Fast.charge @ use.js"
            ]
        )
    }

    // MARK: - R5-9

    func testSynchronousGeneratorAdvancesRunTheirSegment() throws {
        // Writes from a call that is not awaited are never definite, so `?charge` is as precise as a
        // plain `setter()` call gets. Awaiting the result makes the segment's writes definite.
        let cases = [
            ("fresh", "function* gen() { item = new Fast(); yield 0; }", "gen().next();"),
            ("held", "function* gen() { item = new Fast(); yield 0; }", "const it = gen(); it.next();"),
            ("later", "function* gen() { yield 0; item = new Fast(); }", "const it = gen(); it.next();"),
            (
                "twice",
                "function* gen() { yield 0; item = new Fast(); yield 1; }",
                "const it = gen(); it.next(); it.next();"
            ),
            ("looped", "function* gen() { yield 0; item = new Fast(); }", "for (const x of gen()) {}"),
            ("awaited", "function* gen() { item = new Fast(); yield 0; }", "const it = gen(); await it.next();"),
            ("created", "function* gen() { item = new Fast(); yield 0; }", "gen();")
        ]
        let source = [prelude] + cases.map {
            "async function \($0.0)() { let item = new Slow(); \($0.1) \($0.2) return item.charge(); }"
        }
        let report = try analyzeMembers([("use.js", .javascript, "", source.joined(separator: "\n"))])
        XCTAssertEqual(
            try pr53Edges(report, callers: Set(cases.map(\.0)), members: ["charge"]),
            [
                "awaited -> Fast.charge @ use.js",
                "created -> Slow.charge @ use.js",
                "fresh -> ?charge",
                "held -> ?charge",
                "later -> Slow.charge @ use.js",
                "looped -> ?charge",
                "twice -> ?charge"
            ]
        )
    }
}
