@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import FlowDeltaParse
import XCTest

final class PR60ScriptTests: XCTestCase {
    private let prelude = """
    class Slow { charge() { return "Slow"; } }
    class Fast { charge() { return "Fast"; } }
    """

    // MARK: - C1

    func testAwaitedDeclarationResumesAfterTheCallsOwnContinuation() throws {
        func fixture(_ name: String, awaiting: String) -> String {
            """
            async function \(name)() {
                let item = new Slow();
                async function inner() { await 0; item = new Fast(); }
                async function outer() { \(awaiting) }
                async function wrap() {
                    try { return outer(); }
                    finally {}
                }
                await wrap();
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                prelude,
                fixture("declared", awaiting: "const r = await inner();"),
                fixture("expression", awaiting: "await inner();"),
                fixture("logical", awaiting: "await (flag && inner());")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["declared", "expression", "logical"], members: ["charge"]),
            ["declared -> ?charge", "expression -> ?charge", "logical -> ?charge"]
        )
    }

    func testJoinedPromiseCallIsAwaitedWhicheverOrderTheCalleesAreDeclared() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            async function before() {
                let item = new Slow();
                async function set() { await 0; item = new Fast(); }
                async function wrap() { await Promise.all([set()]); }
                await wrap();
                return item.charge();
            }
            async function after() {
                let item = new Slow();
                await wrap();
                return item.charge();
                async function set() { await 0; item = new Fast(); }
                async function wrap() { await Promise.all([set()]); }
            }
            """)
        ])
        // Neither order may treat the joined call as a detached prefix. Reading `Promise.all` inside `wrap`
        // records a possible throw before `set()` runs, so the write is possible rather than definite.
        XCTAssertEqual(
            try pr53Edges(report, callers: ["before", "after"], members: ["charge"]),
            ["after -> ?charge", "before -> ?charge"]
        )
    }

    func testInstanceFieldInitializerMayRunInEitherWalk() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            function direct() {
                let item = new Slow();
                class Box { field = (item = new Fast()); }
                new Box();
                item.charge();
            }
            function replayed() {
                let item = new Slow();
                const make = () => {
                    class Box { field = (item = new Fast()); }
                    new Box();
                };
                make();
                item.charge();
            }
            function never() {
                let item = new Slow();
                class Box { field = (item = new Fast()); }
                item.charge();
            }
            function statically() {
                let item = new Slow();
                class Box { static field = (item = new Fast()); }
                item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["direct", "replayed", "never", "statically"], members: ["charge"]),
            ["direct -> ?charge", "never -> ?charge", "replayed -> ?charge", "statically -> Fast.charge @ use.js"]
        )
    }

    func testRejectedLogicalAwaitOperandReachesCatchAfterDetachedWrites() throws {
        func fixture(_ name: String, operand: String) -> String {
            """
            async function \(name)(p, q) {
                let item = new Slow();
                async function* gen() { await 0; item = new Fast(); yield 1; }
                const it = gen();
                try {
                    void it.next();
                    await \(operand);
                } catch {
                    return item.charge();
                }
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                prelude,
                fixture("plain", operand: "p"),
                fixture("nullish", operand: "(null ?? p)"),
                fixture("either", operand: "(p || q)"),
                fixture("literal", operand: "(null ?? 0)")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["plain", "nullish", "either", "literal"], members: ["charge"]),
            ["either -> ?charge", "literal -> Slow.charge @ use.js", "nullish -> ?charge", "plain -> ?charge"]
        )
    }

    func testTypeScriptThisParameterIsNotAPositionalFormal() throws {
        let report = try analyzeMembers([
            ("use.ts", .typescript, "", """
            \(prelude)
            async function supplied() {
                let item = new Slow();
                function* gen(this: unknown, x = (item = new Fast())) {}
                function wrap() { return gen(1); }
                await wrap();
                item.charge();
            }
            async function omitted() {
                let item = new Slow();
                function* gen(this: unknown, x = (item = new Fast())) {}
                function wrap() { return gen(); }
                await wrap();
                item.charge();
            }
            function direct() {
                let item = new Slow();
                function* gen(this: unknown, x = (item = new Fast())) {}
                gen(1);
                item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["supplied", "omitted", "direct"], members: ["charge"]),
            ["direct -> Slow.charge @ use.ts", "omitted -> Fast.charge @ use.ts", "supplied -> Slow.charge @ use.ts"]
        )
    }

    func testClosureCreatedInsideGeneratorBodyReadsItsInitializedFormal() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            async function hoisted() {
                let item = new Slow();
                let saved;
                const it = gen(1);
                await it.next();
                await saved();
                return item.charge();
                async function* gen(p) { saved = () => { p; item = new Fast(); }; yield 0; }
            }
            async function declaredFirst() {
                let item = new Slow();
                let saved;
                async function* gen(p) { saved = () => { p; item = new Fast(); }; yield 0; }
                const it = gen(1);
                await it.next();
                await saved();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["hoisted", "declaredFirst"], members: ["charge"]),
            ["declaredFirst -> Fast.charge @ use.js", "hoisted -> Fast.charge @ use.js"]
        )
    }

    func testDepthLimitedGeneratorFrameInitializesItsFormals() throws {
        let (body, flow) = try fixture("""
        function run() {
            async function* gen(p, [q] = [], ...rest) { p; yield 0; }
        }
        """)
        let closure = try XCTUnwrap(body.descendants.first { $0.kind == "generator_function_declaration" })
        let scope = try XCTUnwrap(closure.firstChild(fieldName: "body")).range.utf16Range
        let active = Set((0 ..< 16).map { StableID(rawValue: "depth\($0)") })
        var replay = ScriptInvocationEffects(flow: flow, node: body)
        let paths = replay.run(
            closure, parameters: [:], from: .init(values: [:]), context: .init(active: active, mode: .synchronousPrefix)
        )
        let frame = try XCTUnwrap(paths.first { $0.exit == .returned(.truthy) }?.state.iteratorFrame)
        for name in ["p", "q", "rest"] {
            let location = ScriptReceiverFlow.Location(name: name, scope: scope)
            XCTAssertTrue(frame.initialized.contains(location), name)
            XCTAssertTrue(frame.maybeInitialized.contains(location), name)
        }
    }

    func testStarredMethodDefinitionsAreGenerators() throws {
        let (body, flow) = try fixture("""
        function run() {
            const box = { *values() { yield 1; }, plain() {} };
            class Stream { async *pages() { yield 1; } static *ids() {} other() {} }
        }
        """)
        let methods = Dictionary(
            body.descendants.filter { $0.kind == "method_definition" }
                .compactMap { node in node.firstChild(fieldName: "name").map { ($0.text, node) } },
            uniquingKeysWith: { first, _ in first }
        )
        for name in ["values", "pages", "ids"] {
            try XCTAssertTrue(ScriptInvocationEffects.isGenerator(XCTUnwrap(methods[name])), name)
        }
        for name in ["plain", "other"] {
            try XCTAssertFalse(ScriptInvocationEffects.isGenerator(XCTUnwrap(methods[name])), name)
        }
        try XCTAssertTrue(ScriptInvocationEffects.isAsync(XCTUnwrap(methods["pages"])))
        XCTAssertTrue(flow.hasAsyncIterators)
    }

    func testNextOnAPossibleIteratorStillRunsItsCallback() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            async function maybe(flag, cursor) {
                let item = new Slow();
                async function* gen() { yield 0; }
                (flag ? gen() : cursor).next(() => { item = new Fast(); });
                return item.charge();
            }
            async function awaited(flag, cursor) {
                let item = new Slow();
                async function* gen() { yield 0; }
                await (flag ? gen() : cursor).next(() => { item = new Fast(); });
                return item.charge();
            }
            async function known() {
                let item = new Slow();
                async function* gen() { yield 0; }
                gen().next(() => { item = new Fast(); });
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["maybe", "awaited", "known"], members: ["charge"]),
            ["awaited -> ?charge", "known -> Slow.charge @ use.js", "maybe -> ?charge"]
        )
    }

    // MARK: - C2

    func testSuspensionResumesAtTheTopLevelStatementContainingIt() throws {
        // The loop may also finish, so the request joins with a completed path. Its frame still resumes at the loop.
        let looped = try advance("for (const x of xs) { item = new Fast(); yield x; } item = new Late();")
        XCTAssertEqual(looped.progress?.frame?.statement, 0)

        // The await suspends at statement 1 even though the other branch reaches the yield at statement 2.
        let nested = try advance("item = new Early(); if (flag) { await 0; } yield 0; item = new Late();")
        XCTAssertEqual(nested.progress?.frame?.statement, 1)

        let yielded = try advance("item = new Early(); yield 0; item = new Late();")
        XCTAssertEqual(yielded.progress?.frame?.statement, 2)
    }

    func testExhaustedAwaitedAdvancePublishesUncertainProgress() throws {
        let advanced = try advance("yield 0; item = new Fast(); yield 1;", awaited: true, visitLimit: 1)
        guard case .uncertain? = advanced.progress else {
            return XCTFail("Expected uncertain progress, got \(String(describing: advanced.progress))")
        }
        XCTAssertEqual(advanced.writes, ["Fast"])
    }

    func testUndrainableRequestPublishesUncertainProgress() throws {
        let (body, flow) = try fixture("""
        function run() {
            let item = new Slow();
            async function* gen() { await 0; item = new Fast(); yield 1; }
            const it = gen();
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

    // MARK: - Coverage for findings already fixed

    func testFallbackLabeledBreakFromSwitchLeavesTheEnclosingLoop() throws {
        let labeled = try fallback("""
        outer: do {
            switch (flag) { default: break outer; }
            item = new Skipped();
        } while (await false);
        item = new Fast();
        yield 1;
        """)
        XCTAssertEqual(labeled.immediate, ["Fast"])
        XCTAssertTrue(labeled.deferred.isEmpty)

        let unlabeled = try fallback("""
        do {
            switch (flag) { default: break; }
            item = new Inside();
        } while (await false);
        item = new Fast();
        yield 1;
        """)
        XCTAssertEqual(unlabeled.immediate, ["Inside"])
        XCTAssertEqual(unlabeled.deferred, ["Fast"])
    }

    func testAwaitNestedInABranchKeepsItsLaterWritesOnThePrecisePath() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            async function queued(flag) {
                let item = new Slow();
                async function* gen() { if (flag) { await 0; item = new Fast(); } yield 0; }
                const it = gen();
                void it.next();
                await 0;
                return item.charge();
            }
            async function awaited(flag) {
                let item = new Slow();
                async function* gen() { if (flag) { await 0; item = new Fast(); } yield 0; }
                const it = gen();
                await it.next();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["queued", "awaited"], members: ["charge"]),
            ["awaited -> ?charge", "queued -> ?charge"]
        )
    }

    func testCreatingAnAsyncGeneratorRunsNoneOfItsBody() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            \(prelude)
            async function run() {
                let item = new Slow();
                async function* gen() { await 0; item = new Fast(); }
                function make() { return gen(); }
                make();
                gen();
                await 0;
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["run"], members: ["charge"]), ["run -> Slow.charge @ use.js"])
    }

    // MARK: - Helpers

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

    /// The progress one `it.next()` publishes, and the types it may write to `item`.
    private func advance(
        _ source: String, awaited: Bool = false, visitLimit: Int = 50000
    ) throws -> (progress: ScriptIteratorFact.Progress?, writes: Set<String>) {
        let (body, flow) = try fixture("""
        async function run(flag, xs) {
            let item = new Slow();
            async function* gen() { \(source) }
            const it = gen();
            \(awaited ? "await" : "void") it.next();
        }
        """)
        let (call, callback) = try iteratorCall("it.next()", in: body, flow: flow)
        var replay = ScriptInvocationEffects(flow: flow, node: call, visitLimit: visitLimit, atEntry: true)
        let effects = replay.effects(
            of: call, closures: [], direct: .init(), arguments: [], iterator: callback, overriding: [:]
        )
        let update = effects.writes.first { ScriptReceiverFlow.isIteratorProgress($0.location) }
        guard case let .progress(progress)? = update?.callback.iterator else {
            return (nil, types(in: effects.writes))
        }
        return (progress, types(in: effects.writes))
    }

    private func types(in writes: some Sequence<ScriptReceiverFlow.Mutation>) -> Set<String> {
        Set(writes.filter { $0.location.name == "item" }.compactMap(\.hint.type))
    }

    private func fixture(_ source: String, language: SourceLanguage = .javascript) throws
        -> (SyntaxNode, ScriptReceiverFlow)
    {
        let path = language == .typescript ? "use.ts" : "use.js"
        let snapshot = SourceSnapshot(path: path, revision: .init("r"), language: language, text: source)
        let parsed = try SourceAnalyzer().parse(snapshot, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        var flow = ScriptReceiverFlow(entity: entity, language: language, annotations: [])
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
