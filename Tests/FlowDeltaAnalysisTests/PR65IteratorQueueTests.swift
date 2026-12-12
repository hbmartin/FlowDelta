@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR65IteratorQueueTests: XCTestCase {
    // MARK: A1 (R4-1, R2-4)

    func testUnresumableProtectedSiteStaysUncertainAfterRejection() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function load() { throw 0; }
            async function* gen() {
                for await (const x of []) {}
                const v = await load();
                yield v;
            }
            const it = gen();
            const p = it.next();
            try { await p; item = new Unexpected(); } catch { item = new Caught(); }
            await it.next();
            item = new Continued();
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Caught"))
        XCTAssertTrue(result.writes.contains("Continued"))
    }

    /// Guards the R4-1 reviewer's end-to-end example: a declaration await after a `for await` step is not
    /// resumable, so the generator must stay running rather than be recorded as finished. The replay-level
    /// regression is `testUnresumableProtectedSiteStaysUncertainAfterRejection`.
    func testUnresumableAwaitAfterLoopStepKeepsLaterAdvancesReachable() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(PR60Script.prelude)
            class Later { charge() { return "Later"; } }
            async function reviewer(src, load) {
                let item = new Slow();
                async function* gen() {
                    for await (const x of src) {}
                    const v = await load();
                    yield v;
                    item = new Later();
                }
                const it = gen();
                const p = it.next();
                await p;
                item = new Slow();
                await it.next();
                return item.charge();
            }
            """)
        ])
        XCTAssertNotEqual(
            try pr53Edges(report, callers: ["reviewer"], members: ["charge"]),
            ["reviewer -> Slow.charge @ use.js"]
        )
    }

    func testResumableProtectedSiteStillRejectsPrecisely() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function load() { throw 0; }
            async function* gen() {
                for await (const x of []) {}
                await load();
                yield 0;
            }
            const it = gen();
            const p = it.next();
            try { await p; item = new Unexpected(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Caught"))
        XCTAssertFalse(result.writes.contains("Unexpected"))
    }

    func testSettledRequestBeforeQueuedControlKeepsAKnownStart() throws {
        let (body, flow) = try PR60Script.fixture("""
        async function run() {
            async function* gen() { yield 0; yield 1; }
            const it = gen();
            const p0 = it.next();
            const p1 = it.next();
            it.return();
        }
        """)
        var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [], mode: .completion, isAsync: true)))
        let first = try request(named: "p0", in: state)
        let location = flow.iteratorLocation(first.iterator)
        let paths = replay.settleIteratorRequest(first, from: state)
        XCTAssertEqual(paths.map(\.exit), [.normal])
        for path in paths {
            guard case let .pending(pending) = replay.iteratorProgress(at: location, state: path.state) else {
                return XCTFail("Expected the queued requests to remain pending")
            }
            XCTAssertTrue(pending.canStart)
            XCTAssertNil(pending.beforeTail)
            XCTAssertEqual(pending.tail, [.control(.returning([.fulfilled]))])
        }
    }

    func testSettledRequestBeforeQueuedControlDoesNotStartFromUnknownPosition() throws {
        let (body, flow) = try PR60Script.fixture("""
        async function run() {
            async function load() { throw 0; }
            async function* gen() {
                for await (const x of []) {}
                const v = await load();
                yield v;
            }
            const it = gen();
            const p0 = it.next();
            const p1 = it.next();
            it.return();
        }
        """)
        var replay = ScriptInvocationEffects(flow: flow, node: body, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [], mode: .completion, isAsync: true)))
        let first = try request(named: "p0", in: state)
        let location = flow.iteratorLocation(first.iterator)
        let paths = replay.settleIteratorRequest(first, from: state)
        // The rejected `await load()` leaves the generator at a site it cannot resume.
        XCTAssertTrue(paths.contains { $0.exit == .thrown })
        for path in paths where path.exit != .blocked {
            guard case let .pending(pending) = replay.iteratorProgress(at: location, state: path.state) else {
                XCTFail("Expected the queued requests to remain pending")
                continue
            }
            guard case .uncertain = pending.beforeTail else {
                XCTFail("Expected the queue to wait behind an unknown position")
                continue
            }
            XCTAssertFalse(pending.canStart)
            XCTAssertEqual(pending.queued, 0)
            XCTAssertEqual(pending.tail, [.advance, .control(.returning([.fulfilled]))])
        }
    }

    func testUnreplayedRequestBeforeQueuedControlLeavesLaterAdvancesUnknown() throws {
        // The first request cannot be replayed, so the second must not restart the generator from its old frame.
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function* gen() { const v = 1 + (await 0); throw v; }
            const it = gen();
            const p0 = it.next();
            const p1 = it.next();
            it.return();
            try { await p0; } catch {}
            try { await p1; item = new Continued(); } catch {}
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Continued"))
    }

    // MARK: A2 (R3-5)

    func testQueuedAdvanceKeepsDistinctPausePointsApart() throws {
        // The second request resumes after whichever yield the first one reached, then throws.
        let result = try replay("""
        async function run(flag) {
            let item = new Slow();
            async function* gen() {
                try { await 0; if (flag) { yield 1; } else { yield 2; } throw 0; } finally {}
            }
            const it = gen();
            const p1 = it.next();
            const p2 = it.next();
            await p1;
            try { await p2; item = new Continued(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Caught"))
    }

    func testQueuedAdvanceKeepsASharedPausePointPrecise() throws {
        let result = try replay("""
        async function run(flag) {
            let item = new Slow();
            async function* gen() {
                try { await 0; if (flag) { item = new Fast(); } yield 1; throw 0; } finally {}
            }
            const it = gen();
            const p1 = it.next();
            const p2 = it.next();
            await p1;
            try { await p2; item = new Unexpected(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Caught"))
        XCTAssertFalse(result.writes.contains("Unexpected"))
    }

    // MARK: A3 (R2-1)

    func testRepeatedControlSiteDoesNotReuseAnEarlierOutcome() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function fail() { throw 1; }
            async function* gen() { yield 0; }
            const it = gen();
            async function close(v) { await it.return(v); }
            await close(0);
            try { await close(fail()); } catch { item = new Fast(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Fast"))
    }

    func testRepeatedAdvanceSiteRunsTheGeneratorAgain() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function* gen() { yield 0; await 0; throw 1; }
            const it = gen();
            async function pull() { const p = it.next(); await p; }
            await pull();
            try { await pull(); item = new Unexpected(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Caught"))
    }

    func testLoopOpeningRequestQueuesConverges() throws {
        let result = try replay("""
        async function run(xs) {
            let item = new Slow();
            async function* gen() { yield 0; await 0; yield 1; await 0; item = new Fast(); }
            const it = gen();
            for (const x of xs) { const p = it.next(); await p; }
            item = new Continued();
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.isSuperset(of: ["Fast", "Continued"]))
    }

    // MARK: A4 (R2-2)

    func testQueuedControlKeepsAnEscapedIteratorsDelayedWrites() throws {
        func fixture(_ name: String, control: String, escape: String = "consume(it);") -> String {
            """
            async function \(name)(consume, tick) {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); yield 1; }
                const it = gen();
                \(escape)
                item = new Slow();
                \(control)
                await tick();
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                PR60Script.prelude,
                fixture("closed", control: "it.return();"),
                fixture("thrown", control: "it.throw(0).catch(() => {});"),
                fixture("untouched", control: ""),
                fixture("kept", control: "it.return();", escape: "")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["closed", "kept", "thrown", "untouched"], members: ["charge"]),
            ["closed -> ?charge", "kept -> Slow.charge @ use.js", "thrown -> ?charge", "untouched -> ?charge"]
        )
    }

    // MARK: A5 (R2-3)

    func testClosingAnUnstartedOrFinishedGeneratorRunsNothingForLaterConsumers() throws {
        func fixture(_ name: String, before: String) -> String {
            """
            async function \(name)() {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); yield 1; }
                const it = gen();
                \(before)
                item = new Slow();
                it.return();
                for await (const x of it) {}
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                PR60Script.prelude,
                fixture("unstarted", before: ""),
                fixture("finished", before: "await it.next(); await it.next(); await it.next();"),
                fixture("advanced", before: "it.next(); it.next();")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["advanced", "finished", "unstarted"], members: ["charge"]),
            ["advanced -> ?charge", "finished -> Slow.charge @ use.js", "unstarted -> Slow.charge @ use.js"]
        )
    }

    // MARK: A6 (R1-2 leftover)

    func testExhaustedQueueDoesNotForgetAQueuedReturn() throws {
        // Every budget either closes the generator or leaves it at an unknown position, never at a drained yield.
        let (body, flow) = try PR60Script.fixture("""
        function run(flag) {
            async function* gen() {
                try { if (flag) { yield 1; } else { yield 2; } yield 3; item = new Fast(); yield 4; } finally {}
            }
        }
        """)
        let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
        let source = try XCTUnwrap(generator.firstChild(fieldName: "body"))
        let reference = ScriptIteratorFact.Reference(creation: body.id, callable: generator.id)
        let location = flow.iteratorLocation(reference)
        let frame = ScriptIteratorFact.Frame(
            statement: 0, scope: source.range.utf16Range, state: .init(values: [:])
        )
        let pending = ScriptIteratorFact.Pending(
            frame: frame,
            site: nil,
            origin: body.id,
            tail: [.advance, .advance, .control(.returning([.fulfilled]))],
            beforeTail: .ready(frame)
        )
        let close = ScriptInvocationEffects.IteratorRequest(iterator: reference, origin: body.id, number: 2, active: [])
        var sawExhaustion = false
        var sawCompletion = false
        for limit in 1 ... 60 {
            var limited = ScriptInvocationEffects(flow: flow, node: body, visitLimit: limit, atEntry: true)
            var state = ScriptInvocationEffects.State(values: [:])
            limited.recordIterator(.progress(.pending(pending)), at: location, site: body.id, state: &state)
            let paths = limited.settleIteratorRequest(close, from: state)
            for path in paths where path.exit != .blocked {
                let progress = limited.iteratorProgress(at: location, state: path.state)
                if limited.exhausted {
                    sawExhaustion = true
                    guard case .uncertain = progress else {
                        return XCTFail("Limit \(limit) left \(progress) after exhausting the queue")
                    }
                } else if case .complete = progress {
                    sawCompletion = true
                } else {
                    XCTFail("Limit \(limit) left \(progress) after closing the generator")
                }
            }
        }
        XCTAssertTrue(sawExhaustion)
        XCTAssertTrue(sawCompletion)
    }

    // MARK: A7 (R1-3 coverage)

    func testReturnOnOneBranchLeavesTheNextAdvanceUncertain() throws {
        func fixture(_ name: String, close: String) -> String {
            """
            async function \(name)(flag) {
                let item = new Slow();
                async function* gen() { item = new Fast(); yield 0; }
                const it = gen();
                \(close)
                await it.next();
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                PR60Script.prelude,
                fixture("maybe", close: "if (flag) it.return();"),
                fixture("closed", close: "it.return();"),
                fixture("open", close: "")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["closed", "maybe", "open"], members: ["charge"]),
            ["closed -> Slow.charge @ use.js", "maybe -> ?charge", "open -> Fast.charge @ use.js"]
        )
    }

    // MARK: Helpers

    private func request(
        named name: String, in state: ScriptInvocationEffects.State
    ) throws -> ScriptInvocationEffects.IteratorRequest {
        let value = try XCTUnwrap(state.values.first { $0.key.name == name }?.value.settlements?.first)
        guard case let .iteratorRequest(request) = value else {
            XCTFail("Expected an admitted request for \(name)")
            throw XCTSkip("No request")
        }
        return request
    }

    private func replay(_ source: String, isAsync: Bool = true, visitLimit: Int = 2000) throws
        -> (continues: Bool, exhausted: Bool, writes: Set<String>, exits: [ScriptInvocationEffects.Exit])
    {
        let fixture = SourceSnapshot(path: "replay.js", revision: .init("test"), language: .javascript, text: source)
        let parsed = try SourceAnalyzer().parse(fixture, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        let body = entity.body
        let constructors = ["Slow", "Fast", "Continued", "Unexpected", "Caught", "Reached", "Finalized", "Later"]
        let simple = Dictionary(uniqueKeysWithValues: constructors.map { ($0, 0) })
        var flow = ScriptReceiverFlow(
            entity: entity,
            language: .javascript,
            annotations: [],
            simpleConstructors: simple
        )
        flow.collect(in: body)
        var replay = ScriptInvocationEffects(flow: flow, node: body, visitLimit: visitLimit, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        let checkpoint = replay.stopCheckpoint()
        let continues = replay.visit(
            body,
            state: &state,
            context: .init(active: [], mode: .completion, isAsync: isAsync)
        )
        let paths = replay.takeStops(from: checkpoint)
        let writes = paths
            .reduce(into: PR60Script.types(in: state.writes)) { $0.formUnion(PR60Script.types(in: $1.state.writes)) }
        return (continues, replay.exhausted, writes, paths.map(\.exit))
    }
}
