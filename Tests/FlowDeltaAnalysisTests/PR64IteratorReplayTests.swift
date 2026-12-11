@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR64IteratorReplayTests: XCTestCase {
    func testAsyncGeneratorAdoptsReturnBeforeCleanup() throws {
        for body in [
            "try { yield 0; return p; } finally { item = new Fast(); }",
            "yield 0; try { return p; } finally { item = new Fast(); }"
        ] {
            let result = try replay("""
            async function run() {
                let item = new Slow();
                const never = new Promise(() => {});
                async function* gen(p) { \(body) }
                const it = gen(never);
                await it.next();
                const final = it.next();
                const after = it.next();
                await after;
                item = new Unexpected();
            }
            """)
            XCTAssertFalse(result.continues)
            XCTAssertTrue(result.exits.contains(.blocked))
            XCTAssertFalse(result.writes.contains("Fast"))
            XCTAssertFalse(result.writes.contains("Unexpected"))
        }
    }

    func testAsyncGeneratorReturnRejectionEntersItsOwnCatch() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function fail() { throw 1; }
            async function* gen() {
                try { yield 0; return fail(); } catch { item = new Caught(); }
            }
            const it = gen();
            await it.next();
            try { await it.next(); } catch { item = new Unexpected(); }
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertTrue(result.writes.contains("Caught"))
        XCTAssertFalse(result.writes.contains("Unexpected"))
    }

    func testFulfilledAsyncGeneratorReturnRunsCleanupBeforeTheCallerResumes() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            function early() { item = new Unexpected(); }
            function afterCleanup() { item = new Finalized(); }
            let cb = early;
            async function result() { await 0; return 1; }
            async function* gen() {
                try { yield 0; return result(); } finally { cb = afterCleanup; }
            }
            const it = gen();
            await it.next();
            await it.next();
            cb();
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertTrue(result.writes.contains("Finalized"))
        XCTAssertFalse(result.writes.contains("Unexpected"))
    }

    func testSyncGeneratorReturnsPromiseAsIteratorValue() throws {
        let result = try replay("""
        function run() {
            let item = new Slow();
            async function fail() { throw 1; }
            function* gen() { try { yield 0; } finally { return fail(); } }
            const it = gen();
            it.next();
            try { it.return(0); item = new Continued(); } catch { item = new Unexpected(); }
        }
        """, isAsync: false)
        XCTAssertTrue(result.continues)
        XCTAssertTrue(result.writes.contains("Continued"))
        XCTAssertFalse(result.writes.contains("Unexpected"))
    }

    func testPossiblyUnstartedIteratorCanCloseWithoutEnteringFinalizer() throws {
        let result = try replay("""
        function run(flag) {
            let item = new Slow();
            function* gen() { try { yield 0; } finally { throw 1; } }
            const it = gen();
            if (flag) it.next();
            it.return(0);
            item = new Continued();
        }
        """, isAsync: false)
        XCTAssertTrue(result.continues)
        XCTAssertTrue(result.writes.contains("Continued"))
        XCTAssertTrue(result.exits.contains(.thrown))
    }

    func testEmptyImplicitAsyncIteratorStepResumesAfterTheLoop() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function* gen() {
                for await (const x of []) { item = new Unexpected(); }
                try { item = new Reached(); yield 0; } finally {}
            }
            const it = gen();
            await it.next();
            item = new Continued();
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.isSuperset(of: ["Reached", "Continued"]))
        XCTAssertFalse(result.writes.contains("Unexpected"))
    }

    func testImplicitAsyncIteratorStepDoesNotReevaluateIterable() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            function second() { item = new Unexpected(); return 0; }
            function first() { item = new Fast(); produce = second; return 0; }
            let produce = first;
            async function* gen() {
                try { for await (const x of [produce()]) { break; } yield 0; } finally {}
            }
            const it = gen();
            await it.next();
            item = new Continued();
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.isSuperset(of: ["Fast", "Continued"]))
        XCTAssertFalse(result.writes.contains("Unexpected"))
    }

    func testFinalizerImplicitAsyncStepKeepsTheInjectedRejection() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function* gen() {
                try { yield 0; } finally { for await (const x of []) {} item = new Finalized(); }
            }
            const it = gen();
            await it.next();
            try { await it.throw(1); item = new Unexpected(); } catch { item = new Caught(); }
            await it.next();
            item = new Continued();
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.isSuperset(of: ["Finalized", "Caught", "Continued"]))
        XCTAssertFalse(result.writes.contains("Unexpected"))
    }

    func testProtectedAwaitAppliesDetachedWritesBeforeResuming() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            function slow() {}
            function fast() { item = new Fast(); }
            let cb = slow;
            async function detach() { await 0; cb = fast; }
            async function* gen() { try { await 0; cb(); yield 0; } finally {} }
            const it = gen();
            await (detach() && it.next());
        }
        """)
        XCTAssertTrue(result.continues)
        XCTAssertTrue(result.writes.contains("Fast"))
    }

    private func replay(_ source: String, isAsync: Bool = true) throws
        -> (continues: Bool, exhausted: Bool, writes: Set<String>, exits: [ScriptInvocationEffects.Exit])
    {
        let fixture = SourceSnapshot(path: "replay.js", revision: .init("test"), language: .javascript, text: source)
        let parsed = try SourceAnalyzer().parse(fixture, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        let body = entity.body
        let constructors = ["Slow", "Fast", "Continued", "Unexpected", "Caught", "Reached", "Finalized"]
        let simple = Dictionary(uniqueKeysWithValues: constructors.map { ($0, 0) })
        var flow = ScriptReceiverFlow(
            entity: entity,
            language: .javascript,
            annotations: [],
            simpleConstructors: simple
        )
        flow.collect(in: body)
        var replay = ScriptInvocationEffects(flow: flow, node: body, visitLimit: 2000, atEntry: true)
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
