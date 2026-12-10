@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import FlowDeltaParse
import XCTest

final class PR57ScriptAndSwiftTests: XCTestCase {
    func testUnawaitedAdvancesStayQueuedAcrossYield() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }


            function run() {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); }
                const it = gen();
                void it.next();
                void it.next();
                return item.charge();
            }
            async function waited() {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); }
                const it = gen();
                void it.next();
                await it.next();
                return item.charge();
            }
            function single() {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); }
                const it = gen();
                void it.next();
                return item.charge();
            }

            async function withAwait() {
                let item = new Slow();
                async function* gen() { await 0; yield 1; item = new Fast(); }
                const it = gen();
                const alias = it;
                void it.next();
                await alias.next();
                return item.charge();
            }

            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "single", "waited", "withAwait"], members: ["charge"]),
            [
                "run -> Slow.charge @ use.js",
                "single -> Slow.charge @ use.js",
                "waited -> Fast.charge @ use.js",
                "withAwait -> Fast.charge @ use.js"
            ]
        )
    }

    func testResumedAwaitDeclarationsAndBranchesWithDifferentQueueLengths() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function declaration() {
                let item = new Slow();
                async function* gen() { const wait = await 0; yield 1; item = new Fast(); }
                const it = gen();
                void it.next();
                await it.next();
                return item.charge();
            }
            async function conditional(flag) {
                let item = new Slow();
                async function* gen() { yield 0; yield 1; item = new Fast(); }
                const it = gen(), alias = it;
                void it.next();
                if (flag) void alias.next();
                await it.next();
                return item.charge();
            }
            async function rejectsQueuedYield() {
                let item = new Slow();
                async function fail() { await 0; throw 0; }
                async function* gen() { yield fail(); item = new Fast(); }
                const it = gen();
                void it.next().catch(() => {});
                await it.next();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["conditional", "declaration", "rejectsQueuedYield"], members: ["charge"]),
            [
                "conditional -> ?charge",
                "declaration -> Fast.charge @ use.js",
                "rejectsQueuedYield -> Slow.charge @ use.js"
            ]
        )
    }

    func testExhaustedIteratorReplayWidensWithItsSavedFormals() throws {
        let source = SourceSnapshot(path: "use.js", revision: .init("r"), language: .javascript, text: """
        async function run() {
            let item = new Slow();
            function mark() { item = new Fast(); }
            async function* gen(f = mark) { await 0; f(); }
            const it = gen();
            await it.next();
        }
        """)
        let parsed = try SourceAnalyzer().parse(source, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        let call = try XCTUnwrap(entity.body.descendants
            .first { $0.kind == "call_expression" && $0.text == "it.next()" })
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
        XCTAssertEqual(effects.writes.filter { $0.location.name == "item" }.map(\.hint.type), ["Fast"])
        // Only the iterator's now uncertain position is published exactly. The widened write stays possible.
        XCTAssertEqual(effects.definite, [call.id])
        XCTAssertTrue(replay.exhausted)
    }

    func testExhaustedUnawaitedAdvanceStillWidensItsSynchronousPrefix() throws {
        let source = SourceSnapshot(path: "use.js", revision: .init("r"), language: .javascript, text: """
        async function run() {
            let item = new Slow();
            function mark() { item = new Fast(); }
            async function* gen(f = mark) {
                f();
                await 0;
                item = new Later();
                yield 1;
                item = new Another();
            }
            const it = gen();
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
        XCTAssertEqual(effects.writes.filter { $0.location.name == "item" }.map(\.hint.type), ["Fast"])
        let progress = try XCTUnwrap(effects.writes.first { ScriptReceiverFlow.isIteratorProgress($0.location) })
        guard case let .progress(.pending(pending)) = progress.callback.iterator else {
            return XCTFail("Expected an outstanding advance")
        }
        XCTAssertEqual(pending.deferred.filter { $0.location.name == "item" }.map(\.hint.type), ["Later"])
    }

    func testAsyncGeneratorYieldAdoptsTheOperand() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }


            async function run() {
                let item = new Slow();
                async function change() { await 0; item = new Fast(); return 1; }
                async function* gen() { yield change(); }
                await gen().next();
                return item.charge();
            }
            async function explicit() {
                let item = new Slow();
                async function change() { await 0; item = new Fast(); return 1; }
                async function* gen() { yield await change(); }
                await gen().next();
                return item.charge();
            }
            function detached() {
                let item = new Slow();
                async function change() { await 0; item = new Fast(); return 1; }
                async function* gen() { yield change(); }
                void gen().next();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "explicit", "detached"], members: ["charge"]),
            [
                "detached -> Slow.charge @ use.js",
                "explicit -> Fast.charge @ use.js",
                "run -> Fast.charge @ use.js"
            ]
        )
    }

    func testIteratorWideningUsesCapturedDefaultCallbacks() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }


            async function run(flag) {
                let item = new Slow();
                async function* gen(cb = () => { item = new Fast(); }) { if (flag) yield 0; cb(); }
                await gen().next();
                return item.charge();
            }
            async function shallow() {
                let item = new Slow();
                async function* gen(cb = () => { item = new Fast(); }) { cb(); }
                await gen().next();
                return item.charge();
            }
            async function supplied(flag) {
                let item = new Slow();
                async function* gen(cb = () => { item = new Fast(); }) { if (flag) yield 0; cb(); }
                await gen(() => {}).next();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "shallow", "supplied"], members: ["charge"]),
            [
                "run -> ?charge",
                "shallow -> Fast.charge @ use.js",
                "supplied -> Slow.charge @ use.js"
            ]
        )
    }

    func testIteratorWideningSendsLateWritesThroughTheDeferredChannel() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }


            function run(flag) {
                let item = new Slow();
                async function* gen() { if (flag) yield 0; await 0; item = new Fast(); }
                const it = gen();
                void it.next();
                return item.charge();
            }
            function prefix(flag) {
                let item = new Slow();
                async function* gen() { item = new Fast(); if (flag) yield 0; await 0; }
                const it = gen();
                void it.next();
                return item.charge();
            }
            async function settled(flag) {
                let item = new Slow();
                async function* gen() { if (flag) yield 0; await 0; item = new Fast(); }
                const it = gen();
                await it.next();
                return item.charge();
            }

            async function waiting(flag) {
                let item = new Slow();
                async function* gen() { if (flag) yield 0; await 0; item = new Fast(); }
                const it = gen();
                void it.next();
                await 0;
                return item.charge();
            }

            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "prefix", "settled", "waiting"], members: ["charge"]),
            [
                "prefix -> ?charge",
                "run -> Slow.charge @ use.js",
                "settled -> ?charge",
                "waiting -> ?charge"
            ]
        )
    }

    func testRejectedAdvanceCompletesTheIteratorBeforeCatch() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }


            async function run() {
                let item = new Slow();
                async function* gen() { item = new Fast(); throw 0; }
                const it = gen();
                try { await it.next(); } catch {}
                item = new Slow();
                await it.next();
                return item.charge();
            }
            async function after_catch() {
                let item = new Slow();
                async function* gen() { item = new Fast(); throw 0; }
                const it = gen();
                try { await it.next(); } catch {}
                return item.charge();
            }
            async function detached() {
                let item = new Slow();
                async function* gen() { item = new Fast(); throw 0; }
                const it = gen();
                void it.next().catch(() => {});
                item = new Slow();
                await it.next();
                return item.charge();
            }

            async function yieldRejection() {
                let item = new Slow();
                async function fail() { await 0; item = new Fast(); throw 0; }
                async function* gen() { yield fail(); }
                const it = gen();
                try { await it.next(); } catch {
                    item = new Slow();
                    const alias = it;
                    await alias.next();
                    return item.charge();
                }
                return "unreachable";
            }

            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "after_catch", "detached", "yieldRejection"], members: ["charge"]),
            [
                "after_catch -> Fast.charge @ use.js",
                "detached -> Slow.charge @ use.js",
                "run -> Slow.charge @ use.js",
                "yieldRejection -> Slow.charge @ use.js"
            ]
        )
    }

    func testTransitiveWideningLoadsTheIteratorFrame() throws {
        func chain(_ name: String, depth: Int) -> String {
            let helpers = (0 ..< depth).map { "function f\($0)() { return f\($0 + 1)(); }" }
                .joined(separator: "\n")
            return """
            async function \(name)() {
                let item = new Slow();
                function mark() { item = new Fast(); }
                async function* gen(f = mark) { f(); }
                const it = gen();
                \(helpers)
                function f\(depth)() { return it.next(); }
                await f0();
                return item.charge();
            }
            """
        }
        let source = [
            "class Slow { charge() {} } class Fast { charge() {} }",
            chain("shallow", depth: 14), chain("boundary", depth: 15), chain("deep", depth: 17)
        ].joined(separator: "\n")
        let report = try analyzeMembers([("use.js", .javascript, "", source)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["boundary", "deep", "shallow"], members: ["charge"]),
            ["boundary -> ?charge", "deep -> ?charge", "shallow -> ?charge"]
        )
    }

    func testEscapedWhereBinderDoesNotReplaceTheClauseIntroducer() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P { func hit<`where`>(_ value: `where`) -> Int where `where`: Equatable }
            extension P { func hit<U>(_ value: U) -> Int where U: Equatable { 20 } }
            struct Impl: P {}
            func run(_ p: any P) -> Int { p.hit(1) }

            protocol Control { func hit<T>(_ value: T) -> Int where T: Equatable }
            extension Control { func hit<U>(_ value: U) -> Int where U: Equatable { 30 } }
            struct ControlImpl: Control {}
            func control(_ p: any Control) -> Int { p.hit(1) }

            protocol Both { func hit<`where`>(_ value: `where`) -> Int where `where`: Equatable }
            extension Both { func hit<`where`>(_ value: `where`) -> Int where `where`: Equatable { 40 } }
            struct BothImpl: Both {}
            func both(_ p: any Both) -> Int { p.hit(1) }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "control", "both"], members: ["hit"]),
            [
                "both -> Both.hit @ use.swift",
                "control -> Control.hit @ use.swift",
                "run -> P.hit @ use.swift"
            ]
        )
    }
}
