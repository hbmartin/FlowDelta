@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR65IteratorCleanupTests: XCTestCase {
    // MARK: B1 (R3-1)

    func testSyncGeneratorReenteringItselfFromItsFinalizerThrows() throws {
        for (reentry, control) in [
            ("it.return();", "it.return();"),
            ("it.next();", "it.return();"),
            ("it.return();", "it.throw(0);"),
            ("it.next();", "it.throw(0);")
        ] {
            let result = try syncReplay("""
            function run() {
                let item = new Slow();
                function* gen() { try { yield 0; } finally { \(reentry) } }
                const it = gen();
                it.next();
                try { \(control) item = new Continued(); } catch { item = new Caught(); }
            }
            """)
            XCTAssertFalse(result.exhausted, "\(reentry) \(control)")
            XCTAssertTrue(result.continues, "\(reentry) \(control)")
            XCTAssertTrue(result.writes.contains("Caught"), "\(reentry) \(control)")
        }
    }

    func testReenteringFinalizerTerminatesWithTheFullBudget() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", PR60Script.prelude + "\n" + """
            function reentry() {
                let item = new Slow();
                function* gen() { try { yield 0; } finally { it.return(); } }
                const it = gen();
                it.next();
                try { it.return(); } catch { item = new Fast(); }
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["reentry"], members: ["charge"]), ["reentry -> ?charge"])
    }

    func testSyncGeneratorFinalizerWithoutReentryStillCompletes() throws {
        let result = try syncReplay("""
        function run() {
            let item = new Slow();
            function* gen() { try { yield 0; } finally { item = new Finalized(); } }
            const it = gen();
            it.next();
            try { it.return(); item = new Continued(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Continued"))
        XCTAssertFalse(result.writes.contains("Caught"))
    }

    // MARK: B2 (R3-3)

    func testReturnAtTopLevelYieldSkipsLaterFinalizer() throws {
        let sync = try syncReplay("""
        function run() {
            let item = new Slow();
            function* gen() { yield 0; try { flush(); } finally { throw new Error(); } }
            const it = gen();
            it.next();
            try { it.return(); item = new Continued(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(sync.exhausted)
        XCTAssertTrue(sync.writes.contains("Continued"))
        XCTAssertFalse(sync.writes.contains("Caught"))

        let async = try replay("""
        async function run() {
            let item = new Slow();
            async function* gen() { yield 0; try { await flush(); } finally { throw new Error(); } }
            const it = gen();
            await it.next();
            try { await it.return(); item = new Continued(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(async.exhausted)
        XCTAssertTrue(async.writes.contains("Continued"))
    }

    func testReturnFromUncertainPauseKeepsUncoveredYield() throws {
        let result = try syncReplay("""
        function run(flag) {
            let item = new Slow();
            function* gen() { yield 0; try { yield 1; } finally { throw new Error(); } }
            const it = gen();
            it.next();
            if (flag) it.next();
            try { it.return(); item = new Continued(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.isSuperset(of: ["Continued", "Caught"]))
    }

    func testReturnFromUncertainPauseInsideFinalizerStillRunsIt() throws {
        let result = try syncReplay("""
        function run(flag) {
            let item = new Slow();
            function* gen() { try { yield 0; if (flag) { yield 1; } } finally { throw new Error(); } }
            const it = gen();
            it.next();
            if (flag) it.next();
            try { it.return(); item = new Continued(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Caught"))
        XCTAssertFalse(result.writes.contains("Continued"))
    }

    // MARK: B3 (R2-7, R3-4)

    func testThrowRedirectedByFinalizerBreakResumesBody() throws {
        let result = try syncReplay("""
        function run() {
            let item = new Slow();
            function* gen() {
                for (;;) { try { yield 0; } finally { break; } }
                item = new Fast();
                yield 1;
                item = new Reached();
            }
            const it = gen();
            it.next();
            try { it.throw(0); item = new Continued(); } catch {}
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.isSuperset(of: ["Continued", "Fast"]))
    }

    func testReturnRedirectedByFinalizerJumpResumesBody() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", PR60Script.prelude + "\n" + """
            function breaking() {
                let item = new Slow();
                function* gen() { for (;;) { try { yield 0; } finally { break; } } item = new Fast(); yield 1; }
                const it = gen();
                it.next();
                item = new Slow();
                it.return();
                it.next();
                return item.charge();
            }
            function continuing() {
                let item = new Slow();
                function* gen() {
                    for (let i = 0; i < 2; i++) { try { yield 0; } finally { continue; } }
                    item = new Fast();
                }
                const it = gen();
                it.next();
                item = new Slow();
                it.return();
                it.next();
                return item.charge();
            }
            async function awaited() {
                let item = new Slow();
                async function* gen() { for (;;) { try { yield 0; } finally { break; } } item = new Fast(); yield 1; }
                const it = gen();
                await it.next();
                item = new Slow();
                await it.return();
                await it.next();
                return item.charge();
            }
            async function queued() {
                let item = new Slow();
                async function* gen() { for (;;) { try { yield 0; } finally { break; } } item = new Fast(); yield 1; }
                const it = gen();
                await it.next();
                item = new Slow();
                const closed = it.return();
                await 0;
                return item.charge();
            }
            function plain() {
                let item = new Slow();
                function* gen() { for (;;) { try { yield 0; } finally { cleanup(); } } item = new Fast(); yield 1; }
                const it = gen();
                it.next();
                item = new Slow();
                it.return();
                it.next();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["breaking", "continuing", "awaited", "queued", "plain"],
                members: ["charge"]
            ),
            [
                "awaited -> ?charge",
                "breaking -> ?charge",
                "continuing -> ?charge",
                "plain -> Slow.charge @ use.js",
                "queued -> ?charge"
            ]
        )
    }

    // MARK: B4 (R2-8)

    func testAsyncFinalizerReturnCanReject() throws {
        let result = try replay("""
        async function run() {
            let item = new Slow();
            async function fail() { throw 1; }
            const failing = fail();
            async function* gen() { for (;;) { try { yield 0; } finally { return failing; } } }
            const it = gen();
            await it.next();
            try { await it.return(); item = new Continued(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Caught"))
    }

    func testCleanupSummaryReturnRejectsOnlyInAsyncGenerators() throws {
        for (operand, isAsync, mayThrow) in [
            ("failing", true, true),
            ("failing", false, false),
            ("1", true, false)
        ] {
            let (body, flow) = try PR60Script.fixture("""
            function run(failing) {
                function* gen() { for (;;) { try { yield 0; } finally { return \(operand); } } }
            }
            """)
            let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
            let source = try XCTUnwrap(generator.firstChild(fieldName: "body"))
            let summary = ScriptIteratorPrefix(
                flow: flow,
                body: source,
                cleanup: ScriptInvocationEffects.iteratorCleanup(in: source, throwing: false),
                isAsync: isAsync,
                maximumTransfers: 500
            )
            XCTAssertEqual(summary.mayThrow, mayThrow, "\(operand) async: \(isAsync)")
            XCTAssertTrue(summary.mayReturn)
        }
    }

    func testReturnFromUnknownPauseWithoutCleanupFinishesTheGenerator() throws {
        /// After unknown code may have advanced it, return() on a generator with no finally or catch finishes it, so
        /// a later loop over it runs nothing.
        func fixture(_ name: String, close: String) -> String {
            """
            function \(name)(consume) {
                let item = new Slow();
                function* gen() { yield 0; item = new Fast(); yield 1; }
                const it = gen();
                consume(it);
                item = new Slow();
                \(close)
                for (const x of it) {}
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                PR60Script.prelude, fixture("closed", close: "it.return();"), fixture("open", close: "")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["closed", "open"], members: ["charge"]),
            ["closed -> Slow.charge @ use.js", "open -> ?charge"]
        )
    }

    func testCleanupSummarySwitchSkipsCasesWithADifferentLiteral() throws {
        for (selector, label, mayThrow) in [
            ("1", "\"a\"", false),
            ("true", "false", false),
            ("null", "null", true),
            ("true", "true", true),
            ("1", "1", true),
            ("\"a\"", "\"a\"", true)
        ] {
            let (body, flow) = try PR60Script.fixture("""
            function run() {
                function* gen() {
                    try { yield 0; } finally { switch (\(selector)) { case \(label): throw 0; } }
                }
            }
            """)
            let generator = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
            let source = try XCTUnwrap(generator.firstChild(fieldName: "body"))
            let summary = ScriptIteratorPrefix(
                flow: flow,
                body: source,
                cleanup: ScriptInvocationEffects.iteratorCleanup(in: source, throwing: false),
                isAsync: false,
                maximumTransfers: 500
            )
            // A literal case either always or never matches its selector.
            XCTAssertEqual(summary.mayThrow, mayThrow, "switch (\(selector)) case \(label)")
            XCTAssertEqual(summary.mayFallThrough, !mayThrow, "switch (\(selector)) case \(label)")
        }
    }

    // MARK: B5 (R2-6)

    func testIdleAsyncThrowRunsPostCatchCodeBeforeReturning() throws {
        let generator = "async function* gen() { for (;;) { try { yield 0; } catch {} item = new Fast(); } }"
        let report = try analyzeMembers([
            ("use.js", .javascript, "", PR60Script.prelude + "\n" + """
            async function idle() {
                let item = new Slow();
                \(generator)
                const it = gen();
                await it.next();
                item = new Slow();
                const thrown = it.throw(0);
                return item.charge();
            }
            async function delayed() {
                let item = new Slow();
                async function* gen() { try { yield 0; } catch {} item = new Fast(); yield 1; }
                const it = gen();
                const first = it.next();
                const thrown = it.throw(0);
                item = new Slow();
                await 0;
                return item.charge();
            }
            async function handled() {
                let item = new Slow();
                async function* gen() { for (;;) { try { yield 0; return; } catch {} item = new Fast(); } }
                const it = gen();
                await it.next();
                item = new Slow();
                const thrown = it.throw(0);
                return item.charge();
            }
            async function running() {
                let item = new Slow();
                async function* gen() { try { yield 0; } catch {} item = new Fast(); }
                const it = gen();
                const first = it.next();
                item = new Slow();
                const thrown = it.throw(0);
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["idle", "delayed", "handled", "running"], members: ["charge"]),
            ["delayed -> ?charge", "handled -> ?charge", "idle -> ?charge", "running -> Slow.charge @ use.js"]
        )
    }

    // MARK: B6 (R1-5)

    func testReturnedSyncIteratorResultIsTruthy() throws {
        for (generator, call) in [
            ("function* gen() { yield 0; }", "it.return()"),
            ("function* gen() { try { yield 0; } catch {} }", "it.throw(0)"),
            ("function* gen() { yield 0; yield 1; }", "it.next()"),
            ("function* gen() { yield 0; return null; }", "it.next()")
        ] {
            let result = try syncReplay("""
            function run() {
                let item = new Slow();
                \(generator)
                const it = gen();
                it.next();
                function step() { return \(call); }
                return step() || (item = new Fast());
            }
            """)
            XCTAssertFalse(result.writes.contains("Fast"), call)
            XCTAssertTrue(result.exits.contains(.returned(.truthy)), call)
            XCTAssertTrue(result.exits.allSatisfy { $0 == .returned(.truthy) || $0 == .thrown }, call)
        }
    }

    // MARK: B7 (R1-1, R2-5 coverage on the widening path)

    func testWidenedThrowRunsFinalizerAndRejects() throws {
        let result = try syncReplay("""
        function run() {
            let item = new Slow();
            function* gen() { for (;;) { try { yield 0; } finally { item = new Finalized(); } } }
            const it = gen();
            it.next();
            try { it.throw(0); item = new Unexpected(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.isSuperset(of: ["Caught", "Finalized"]))
        XCTAssertFalse(result.writes.contains("Unexpected"))

        let report = try analyzeMembers([
            ("use.js", .javascript, "", PR60Script.prelude + "\n" + """
            function finalized() {
                let item = new Slow();
                function* gen() { for (;;) { try { yield 0; } finally { item = new Fast(); } } }
                const it = gen();
                it.next();
                item = new Slow();
                try { it.throw(0); } catch { return item.charge(); }
            }
            function handled() {
                let item = new Slow();
                function* gen() { for (;;) { try { yield 0; } catch {} item = new Fast(); yield 1; } }
                const it = gen();
                it.next();
                item = new Slow();
                it.throw(0);
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["finalized", "handled"], members: ["charge"]),
            ["finalized -> ?charge", "handled -> ?charge"]
        )
    }

    // MARK: Helpers

    private func syncReplay(_ source: String) throws
        -> (continues: Bool, exhausted: Bool, writes: Set<String>, exits: [ScriptInvocationEffects.Exit])
    {
        try replay(source, isAsync: false)
    }

    /// A small budget turns unbounded replay into visible exhaustion instead of a stack overflow.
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
